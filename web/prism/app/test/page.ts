// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// As much of a document as the application touches, for its tests in plain
// Node. An element here refuses what the application never sets, so a test
// that drew it says so: no handler, no address, no HTML.

type Listener = (event: any) => void;

export class Page {
  readonly tagName: string;
  readonly attributes = new Map<string, string>();
  readonly style: Record<string, string> = {};
  readonly #listeners = new Map<string, Listener[]>();
  #value = "";
  children: (Page | string)[] = [];
  /** Taken out of what it was in. What was never put anywhere is taken to be on the screen. */
  #isOut = false;
  /** That it opened or closed is about to be said. */
  #isTold = false;
  parentElement: Page | undefined;
  selectionStart = 0;
  selectionEnd = 0;
  disabled = false;
  inert = false;
  checked = false;
  files: File[] = [];
  src = "";
  scrollTop = 0;
  scrollHeight = 0;
  clientHeight = 0;
  rect = { x: 0, y: 0, width: 0, height: 0 };

  constructor(tagName: string) {
    this.tagName = tagName;
  }

  get innerHTML(): string {
    throw new Error("no HTML is read here");
  }
  set innerHTML(_: string) {
    throw new Error("no HTML is written here");
  }

  get value(): string {
    return this.#value;
  }
  /** What a browser makes of a text: a field of several lines ends each with one character, and one of a single line has none. The caret is left at its end. */
  set value(text: string) {
    this.#value = this.tagName === "textarea" ? text.replace(/\r\n?/g, "\n") : this.tagName === "input" ? text.replace(/[\r\n]/g, "") : text;
    this.selectionStart = this.selectionEnd = this.#value.length;
  }
  setRangeText(text: string, from: number, to: number, _: "preserve"): void {
    const [start, end] = [this.selectionStart, this.selectionEnd].map((at) => (at <= from ? at : at < to ? from : at - (to - from) + text.length)) as [number, number];
    this.#value = this.#value.slice(0, from) + text + this.#value.slice(to);
    [this.selectionStart, this.selectionEnd] = [start, end];
  }
  /** A person selects from `from` to `to`, or puts the caret there. */
  selects(from: number, to = from): void {
    [this.selectionStart, this.selectionEnd] = [from, to];
  }
  /** Whether nobody can press or type here: it, or what it is in, is inert. */
  get #isStill(): boolean {
    for (let one: Page | undefined = this; one; one = one.parentElement) if (one.inert) return true;
    return false;
  }
  /** A person puts `text` where the caret is, over what is selected. */
  types(text: string): void {
    if (this.#isStill) return;
    const how = { inputType: text === "" ? "deleteContentBackward" : "insertText" };
    this.dispatch("beforeinput", how);
    const [from, to] = [this.selectionStart, this.selectionEnd];
    this.#value = this.#value.slice(0, from) + text + this.#value.slice(to);
    this.selects(from + text.length);
    this.dispatch("input", how);
  }
  /** A person deletes the letter before the caret. */
  deletes(): void {
    const how = { inputType: "deleteContentBackward" };
    this.dispatch("beforeinput", how);
    const at = this.selectionStart;
    this.#value = this.#value.slice(0, Math.max(0, at - 1)) + this.#value.slice(at);
    this.selects(Math.max(0, at - 1));
    this.dispatch("input", how);
  }
  /** A person presses Undo or Redo: the field says `text` again, with what came back selected or the caret behind it. */
  brings(back: "historyUndo" | "historyRedo", text: string, from: number, to = from): void {
    this.dispatch("beforeinput", { inputType: back });
    this.#value = text;
    this.selects(from, to);
    this.dispatch("input", { inputType: back });
  }

  /** The desktop app's engine on Linux hands these words on to nobody (`test/told.json`), so no page is given them: by the attribute, however it is spelt, or by the property a browser writes into it. */
  get ariaDescription(): string | null {
    return null;
  }
  set ariaDescription(words: string | null) {
    throw new Error(`"${words}" as an aria-description is told to nobody on Linux: sayings (dom.ts) says it`);
  }

  setAttribute(name: string, value: string): void {
    if (name.toLowerCase() === "aria-description") this.ariaDescription = value;
    const isOpened = name === "open" && !this.open;
    this.attributes.set(name, value);
    if (name === "value") this.value = value;
    if (isOpened) this.#toggles();
  }
  removeAttribute(name: string): void {
    const isClosed = name === "open" && this.open;
    this.attributes.delete(name);
    if (isClosed) this.#toggles();
  }
  /** A browser says that something opened or closed once whatever did it is done, and once for all of it. */
  #toggles(): void {
    if (this.#isTold) return;
    this.#isTold = true;
    queueMicrotask(() => {
      this.#isTold = false;
      this.dispatch("toggle");
    });
  }
  hasAttribute(name: string): boolean {
    return this.attributes.has(name);
  }
  getAttribute(name: string): string | null {
    return this.attributes.get(name) ?? null;
  }
  toggleAttribute(name: string, on: boolean): void {
    if (on) this.setAttribute(name, "");
    else this.removeAttribute(name);
  }

  readonly classList = {
    add: (name: string) => this.classList.toggle(name, true),
    remove: (name: string) => this.classList.toggle(name, false),
    toggle: (name: string, on: boolean) => {
      const names = new Set((this.getAttribute("class") ?? "").split(" ").filter(Boolean));
      if (on) names.add(name);
      else names.delete(name);
      this.setAttribute("class", [...names].join(" "));
    },
    contains: (name: string) => (this.getAttribute("class") ?? "").split(" ").includes(name),
  };

  get open(): boolean {
    return this.attributes.has("open");
  }
  set open(on: boolean) {
    this.toggleAttribute("open", on);
  }

  /** Whether `other` is this or in it. */
  contains(other: Page | null | undefined): boolean {
    for (let one = other ?? undefined; one; one = one.parentElement) if (one === this) return true;
    return false;
  }
  get id(): string {
    return this.getAttribute("id") ?? "";
  }
  get isConnected(): boolean {
    return this.parentElement?.isConnected ?? !this.#isOut;
  }

  get hidden(): boolean {
    return this.attributes.has("hidden");
  }
  set hidden(on: boolean) {
    this.toggleAttribute("hidden", on);
  }

  append(...children: (Page | string)[]): void {
    for (const child of children) {
      if (typeof child !== "string") {
        child.remove();
        child.parentElement = this;
        child.#isOut = false;
      }
      this.children.push(child);
    }
  }
  prepend(...children: (Page | string)[]): void {
    const after = this.children.filter((child) => !children.includes(child));
    this.replaceChildren(...children, ...after);
  }
  appendChild(child: Page): Page {
    this.append(child);
    return child;
  }
  replaceChildren(...children: (Page | string)[]): void {
    for (const child of this.children) if (typeof child !== "string") child.#leaves();
    this.children = [];
    this.append(...children);
  }
  get firstElementChild(): Page | null {
    return this.children.find((child): child is Page => typeof child !== "string") ?? null;
  }
  get nextElementSibling(): Page | null {
    const among = this.parentElement?.children.filter((child): child is Page => typeof child !== "string") ?? [];
    return among[among.indexOf(this) + 1] ?? null;
  }
  insertBefore(child: Page, next: Page | null): Page {
    child.remove();
    this.children = next === null ? [...this.children, child] : this.children.flatMap((one) => (one === next ? [child, one] : [one]));
    child.parentElement = this;
    child.#isOut = false;
    return child;
  }
  replaceWith(...others: Page[]): void {
    const { parentElement } = this;
    if (!parentElement) return;
    parentElement.children = parentElement.children.flatMap((child) => (child === this ? others : [child]));
    for (const other of others) other.parentElement = parentElement;
    this.#leaves();
  }
  remove(): void {
    if (this.parentElement) this.parentElement.children = this.parentElement.children.filter((child) => child !== this);
    this.#leaves();
  }
  #leaves(): void {
    // A browser gives the keyboard of what goes to nothing.
    if (this.contains(globalThis.document?.activeElement as unknown as Page)) Object.assign(document, { activeElement: document.body });
    this.parentElement = undefined;
    this.#isOut = true;
  }

  get textContent(): string {
    return this.children.map((child) => (typeof child === "string" ? child : child.textContent)).join("");
  }
  set textContent(text: string) {
    this.replaceChildren(...(text === "" ? [] : [text]));
  }

  /** What an assistive program says of it besides what it is called: the words of what it is described by, wherever in its page that stands. Nothing where it names nothing that is there. */
  get described(): string | null {
    const ids = (this.getAttribute("aria-describedby") ?? "").split(" ").filter(Boolean);
    let top: Page = this;
    while (top.parentElement) top = top.parentElement;
    const said = ids.flatMap((id) => [top, ...top.all].filter((one) => one.getAttribute("id") === id).map((one) => one.textContent));
    return said.length > 0 ? said.join(" ") : null;
  }

  /** Every element under this one, in the document's order. */
  get all(): Page[] {
    return this.children.flatMap((child) => (typeof child === "string" ? [] : [child, ...child.all]));
  }
  tagged(...tags: string[]): Page[] {
    return this.all.filter(({ tagName }) => tags.includes(tagName));
  }
  /** Those under this one that `selector` names: tags, classes and ids, each within the one before. */
  querySelectorAll(selector: string): Page[] {
    let found: Page[] = [this];
    for (const one of selector.split(" ")) found = found.flatMap((within) => (one.startsWith(".") ? within.classed(one.slice(1)) : one.startsWith("#") ? within.all.filter(({ id }) => id === one.slice(1)) : within.tagged(one)));
    return found;
  }
  querySelector(selector: string): Page | null {
    return this.querySelectorAll(selector)[0] ?? null;
  }
  /** This one, or the next it is in, that has any of the classes in `selector`, or is called by any of its tags. */
  closest(selector: string): Page | null {
    const names = selector.split(",").map((one) => one.trim());
    return names.some((name) => (name.startsWith(".") ? this.classList.contains(name.slice(1)) : this.tagName === name)) ? this : (this.parentElement?.closest(selector) ?? null);
  }
  classed(name: string): Page[] {
    return this.all.filter((element) => element.classList.contains(name));
  }
  /** What a button says that it does: what it asks, for as long as it does. One that is a picture, with no label and no words, is called by its title. */
  get says(): string {
    return this.getAttribute("aria-label") ?? (this.textContent || (this.getAttribute("title") ?? ""));
  }
  /** The first button whose words or name are `label`. */
  button(label: string): Page {
    const found = this.tagged("button").find((made) => made.textContent === label || made.says === label);
    if (!found) throw new Error(`no button "${label}" among ${this.tagged("button").map((made) => made.textContent || made.says).join(" | ")}`);
    return found;
  }

  addEventListener(type: string, run: Listener): void {
    this.#listeners.set(type, [...(this.#listeners.get(type) ?? []), run]);
  }
  removeEventListener(type: string, run: Listener): void {
    this.#listeners.set(type, (this.#listeners.get(type) ?? []).filter((held) => held !== run));
  }
  dispatch(type: string, more: object = {}): void {
    // What is filled in or pressed, or has the keyboard, is heard of by all it is in, and by the document last.
    const heard = ["input", "change", "click", "focusin", "focusout"].includes(type);
    let event: object | undefined;
    for (let one: Page | undefined = this; one; one = heard ? (one.parentElement ?? (one === (document.body as unknown) ? itself : undefined)) : undefined) for (const run of one.#listeners.get(type) ?? []) run(event ??= { type, target: this, preventDefault() {}, stopPropagation() {}, ...more });
  }
  click(): void {
    if (this.disabled || this.#isStill) return;
    this.dispatch("click");
    // A browser opens and closes what is folded once its summary was heard.
    if (this.tagName === "summary" && this.parentElement) this.parentElement.open = !this.parentElement.open;
  }
  /** Tells whoever listens of an event, as a page's own script may. */
  dispatchEvent(event: { type: string }): void {
    this.dispatch(event.type);
  }
  focus(): void {
    const had = document.activeElement as unknown as Page | null;
    if (had === this) return;
    // What has the keyboard no more has lost it by the time that it is told so.
    Object.assign(document, { activeElement: document.body });
    had?.dispatch?.("focusout", { relatedTarget: this });
    Object.assign(document, { activeElement: this });
    this.dispatch("focusin");
  }
  checkVisibility(): boolean {
    return this.isConnected && !this.hidden && (this.parentElement?.checkVisibility() ?? true);
  }
  scrollIntoView(): void {}
  showPopover(): void {}
  /** A dialog is open until it is closed, and says so then. */
  showModal(): void {
    this.open = true;
  }
  close(): void {
    if (!this.open) return;
    this.open = false;
    queueMicrotask(() => this.dispatch("close"));
  }
  scrollBy(_: number, by: number): void {
    this.scrollTop += by;
  }
  setPointerCapture(): void {}
  get offsetWidth(): number {
    return this.rect.width;
  }
  get offsetHeight(): number {
    return this.rect.height;
  }
  getBoundingClientRect(): object {
    const { x, y, width, height } = this.rect;
    return { ...this.rect, left: x, top: y, right: x + width, bottom: y + height };
  }
}

/** The document there is, which hears of what its body is told of. */
let itself: Page | undefined;

/** What waits for the screen to be drawn next. */
let frames: ((at: number) => void)[] = [];
/** The screen is drawn: what waited for it runs. It is drawn by itself a moment after something waits. */
export function painted(): void {
  const due = frames;
  frames = [];
  for (const run of due) run(performance.now());
}

/** `element` is scrolled, and the screen is drawn of it. Nothing of it is measured as that is told: WebKit would hold no line in it from then on. */
export function scrolled(element: Page): void {
  const own = ["scrollTop", "scrollHeight", "clientHeight"].map((name) => [name, Object.getOwnPropertyDescriptor(element, name)] as const);
  let measured: string | undefined;
  for (const [name, is] of own) {
    Object.defineProperty(element, name, { configurable: true, get: () => ((measured ??= name), is?.get ? is.get.call(element) : is?.value), set: (to) => (is?.set ? is.set.call(element, to) : is && (is.value = to)) });
  }
  element.dispatch("scroll");
  for (const [name, is] of own) is ? Object.defineProperty(element, name, is) : delete (element as unknown as Record<string, unknown>)[name];
  if (measured) throw new Error(`its ${measured} is read as its scroll is told`);
  painted();
}

/** Makes `document` one of these, in a window that is listened to as one of them is, and returns its body. */
export function page(): Page {
  const [body, defaultView] = [new Page("body"), new Page("window")];
  itself = new Page("document");
  Object.assign(globalThis, {
    innerWidth: 1280,
    innerHeight: 800,
    // Nothing is laid out here, so nothing is selected, unless a test has its own say what is.
    ...("getSelection" in globalThis ? {} : { getSelection: () => null }),
    requestAnimationFrame: (run: (at: number) => void) => {
      if (frames.push(run) === 1) setImmediate(painted);
    },
    ResizeObserver: class {
      // What has another size says none: nothing here is laid out.
      readonly #hears = () => this.told([]);
      readonly told: (changed: never[]) => void;
      constructor(told: (changed: never[]) => void) {
        this.told = told;
      }
      observe(on: Page): void {
        on.addEventListener("resized", this.#hears);
      }
      unobserve(on: Page): void {
        on.removeEventListener("resized", this.#hears);
      }
      disconnect(): void {}
    },
    // Nothing tells of what a page changes in itself: a test says what happens to the window.
    MutationObserver: class {
      observe(): void {}
      disconnect(): void {}
    },
    addEventListener: defaultView.addEventListener.bind(defaultView),
    removeEventListener: defaultView.removeEventListener.bind(defaultView),
    document: { body, defaultView, documentElement: new Page("html"), activeElement: body, createElement: (tag: string) => new Page(tag), createElementNS: (_ns: string, tag: string) => new Page(tag), addEventListener: itself.addEventListener.bind(itself), removeEventListener: itself.removeEventListener.bind(itself), visibilityState: "visible", hasFocus: () => inFront },
  });
  inFront = true;
  return body;
}

let inFront = true;
/** The window comes to the front, or another one takes its place. */
export function comesToFront(is: boolean): void {
  inFront = is;
  happens(is ? "focus" : "blur");
}

/** The kernel takes the focus from the page, as for a card, and the page's browser forgets what had it. WebKit tells of that `after` the page lost it, and the others before. */
export function isTaken(after = false): void {
  const had = document.activeElement as unknown as Page;
  Object.assign(document, { activeElement: document.body });
  if (after) comesToFront(false);
  had.dispatch("focusout");
  if (!after) comesToFront(false);
}

/** Something happens on the document itself: a press, or a key. */
export const happensOn = (type: string, more: object = {}): void => itself?.dispatch(type, more);

/** Something happens to the window: it is made another size, or a key is pressed. */
export const happens = (type: string, more: object = {}): void => (document.defaultView as unknown as Page).dispatch(type, more);

export const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
