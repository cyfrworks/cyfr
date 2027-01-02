// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's whole way of making markup: elements, attributes and
// text. Nothing here reads HTML, and what could run or load something
// is no attribute it sets: what comes from a person, an Aqua or a stranger
// is shown as what it says.

import { isTab } from "../../shared/src/keys.ts";
import { type SymbolName, symbol } from "./icons.ts";

export type Child = Node | string | false | undefined;

/** What an attribute may not be: a handler, or an address a page follows by itself. */
const NEVER = /^(?:on|href$|src|action$|formaction$|style$|data$|xlink:)/i;

export function el<Tag extends keyof HTMLElementTagNameMap>(tag: Tag, attributes: Record<string, string | undefined> = {}, ...children: Child[]): HTMLElementTagNameMap[Tag] {
  const made = document.createElement(tag);
  for (const [name, value] of Object.entries(attributes)) {
    if (NEVER.test(name)) throw new TypeError(`${name} isn’t set here`);
    if (value !== undefined) made.setAttribute(name, value);
  }
  made.append(...children.filter((child) => child !== undefined && child !== false));
  return made;
}

/** The press of a key that is under way. */
let press: Event | undefined;
/** The press that is under way: what a key does before it waits for anything is that press itself, and whatever comes of it later is nobody's press. */
export const pressing = (): Event | undefined => press;

export function button(label: string, run: () => unknown, attributes: Record<string, string | undefined> = {}): HTMLButtonElement {
  const made = el("button", { type: "button", ...attributes }, label);
  made.addEventListener("click", (event) => {
    const before = press;
    press = event;
    try {
      void run();
    } finally {
      press = before;
    }
  });
  return made;
}

/** A button that is a picture: what it does is its name, and no text of the page's. It is called by its title alone: a label besides would have it said twice, since a title is handed on as what a key is described by wherever it is not its name. */
export function icon(name: string, picture: SymbolName, run: () => unknown): HTMLButtonElement {
  const made = button("", run, { class: "icon", title: name });
  made.append(symbol(picture));
  return made;
}

/** The drop of water beside whoever of the crew is the Aqua, where a list of them stands. "Aqua" is its word, for whoever hears the page and as one points at it. */
export function aquaMark(): HTMLElement {
  const made = el("span", { class: "aqua-mark", role: "img", "aria-label": "Aqua", title: "Aqua" });
  made.append(symbol("drop"));
  return made;
}

/** A copy affordance whose icon is drawn by the application stylesheet. */
export const copyButton = (name: string, run: () => unknown): HTMLButtonElement =>
  button("", run, { class: "icon copy", title: name });

/** What gets the focus once the page has it, and what had it on the page as that was asked for. */
let next: { element: HTMLElement; from: Element | null } | undefined;

function gets(): void {
  if (!next) return;
  const { element, from } = next;
  next = undefined;
  const at = document.activeElement;
  // Its person looks at the page as it stands: nothing is scrolled.
  if (element.isConnected && (at === from || at === document.body)) element.focus({ preventScroll: true });
}

/** Has `element` get the focus as the page gets it next. */
function waits(element: HTMLElement): void {
  next = { element, from: document.activeElement };
  addEventListener("focus", gets, { once: true });
}

/**
 * Moves the focus to `element` where the page has it. Under a card of the kernel's, or behind another window, it has not, and to take it there is to take
 * the keyboard from what its person is at: `element` gets it once the page has it again, unless something else on the page got it first.
 */
export function focuses(element: HTMLElement | null | undefined, options?: FocusOptions): void {
  if (!element) return;
  if (document.hasFocus()) element.focus(options);
  else waits(element);
}

/** Has whoever pressed a button that is gone by now be at `element`, unless they turned to something else since. */
export function leadsBack(element: HTMLElement | null | undefined): void {
  const at = document.activeElement;
  if (!at?.isConnected || at === document.body) focuses(element);
}

/** What lost the focus last, as long as nothing was done on the page since, and whether its person is letting go of what has it: by a press, or by Tab. */
let left: HTMLElement | undefined;
let goes = false;

/** The page has the focus no more. What had it until now has it again with the page: a browser may keep that as another window takes the focus, and forget it as a card comes meanwhile. */
function loses(): void {
  if (left) waits(left);
  left = undefined;
}

/**
 * Has what had the focus have it again each time the page does. As the kernel takes the focus from the application, for a card or for its line, a browser
 * forgets what had it here, and gives it back to the page alone: what is typed then is typed to nothing. What its person let go of on the page before
 * that, by a press beside it or by a key, is not brought back, nor what they left by Tab, which comes in again at the page's other end. Where they come back
 * by a press on the page, what is under it has the focus, and nothing that waited for it.
 */
export function keepsFocus(): void {
  document.addEventListener("focusout", ({ target }) => {
    left = goes ? undefined : (target as HTMLElement);
    // WebKit tells of it once the page has the focus no more, and the others before.
    if (!document.hasFocus()) loses();
  });
  addEventListener("blur", loses);
  // With another key held, Tab is the browser's own or the system's, and leads to nothing on the page.
  document.addEventListener("keydown", (event) => void (goes = isTab(event) && !event.ctrlKey && !event.altKey && !event.metaKey), true);
  // What a press takes the focus from loses it right after this. Where the press ends may be off the page, and is not told here then.
  document.addEventListener("mousedown", () => void (goes = true), true);
  for (const done of ["focusin", "pointermove", "mouseup", "keyup"]) document.addEventListener(done, () => void ([left, goes] = [undefined, false]), true);
  document.addEventListener("pointerdown", () => void (next = undefined), true);
}

/** Tells `hears` each time this page is before its person again: from another window, or another tab. Returns what ends the telling. */
export function comesBack(hears: () => void): () => void {
  const sees = () => void (document.visibilityState !== "hidden" && hears());
  addEventListener("focus", sees);
  document.addEventListener("visibilitychange", sees);
  return () => {
    removeEventListener("focus", sees);
    document.removeEventListener("visibilitychange", sees);
  };
}

/** What is said of something to whoever does not see it has an id of its own, by which that is described. */
let worded = 0;

/**
 * Words that an assistive program says of something besides what it is called. They stand in `element`, which nobody sees and which belongs anywhere in
 * the page of what they are said of. `of` has `made` described by `words` (`aria-describedby`), or by nothing more where there are none. The same words
 * are kept once. No `aria-description` says them: the desktop app's engine on Linux hands that on to nobody (`test/told.json`). The same engine tells
 * nobody of words that change while what they are said of has the focus: those are heard once its person comes back to it.
 */
export function sayings(): { element: HTMLElement; of(made: HTMLElement, words?: string | false): void } {
  const element = el("div", { hidden: "" });
  const kept = new Map<string, string>();
  return {
    element,
    of(made, words) {
      if (!words) return made.removeAttribute("aria-describedby");
      let id = kept.get(words);
      if (id === undefined) {
        id = `said-${++worded}`;
        kept.set(words, id);
        element.append(el("span", { id }, words));
      }
      made.setAttribute("aria-describedby", id);
    },
  };
}

/** What on the page has the focus, or gets it once the page has it again. */
export const focused = (): Element | null => next?.element ?? document.activeElement;

/** How wide a note may be, to be read well, and what it keeps clear of the edges and of its button. */
const NOTE = { widest: 480, clear: 8, gap: 4 };

/** Puts `note` at `made`: beneath it, or above where there is more room, and to the side that has more. It lies over all of the page, so nothing there cuts it off or moves by it. One that is longer than its room is scrolled. */
function places(note: HTMLElement, made: HTMLElement): void {
  const { left, right, top, bottom } = made.getBoundingClientRect();
  const { clientWidth: wide, clientHeight: high } = document.documentElement;
  const isEnd = left + right > wide;
  const [above, beneath] = [top, high - bottom].map((room) => room - NOTE.gap - NOTE.clear) as [number, number];
  Object.assign(note.style, {
    maxWidth: `${Math.min(NOTE.widest, (isEnd ? right : wide - left) - NOTE.clear)}px`,
    maxHeight: "none",
    left: isEnd ? "auto" : `${left}px`,
    right: isEnd ? `${wide - right}px` : "auto",
  });
  const isOver = note.offsetHeight > beneath && above > beneath;
  Object.assign(note.style, {
    maxHeight: `${isOver ? above : beneath}px`,
    top: isOver ? "auto" : `${bottom + NOTE.gap}px`,
    bottom: isOver ? `${high - top + NOTE.gap}px` : "auto",
  });
}

/** What a first press found: what the second would do, to what was `seen` then, and what `comes` of it. Or why that is not known, or what is done `instead` where there is nothing to ask. */
export type Found<Seen> = { label: string; seen: Seen; comes?: Child } | { trouble: string } | { instead(): unknown };
/** What a button that asks twice says, and what its first press reads: it `reads` meanwhile. */
export interface Asks<Seen> {
  comes?: Child;
  reads?: string;
  /** It reads, and changes nothing on the page: its person may have turned to something else there by the time it is done. */
  look?(): Promise<Found<Seen> | undefined>;
}
/** Notes have ids of their own, by which their buttons are described. */
let notes = 0;
/** How far a key moves what a note says that is longer than its room: by a line, or by the most of what is seen. */
const MOVES: Record<string, (seen: number) => number> = { ArrowDown: () => 40, ArrowUp: () => -40, PageDown: (seen) => seen * 0.9, PageUp: (seen) => seen * -0.9 };

/**
 * A button for what cannot be taken back: a first press asks, and a second does it. A sandboxed page has no dialog to ask in.
 * It stays as it is where it is, so that the second press is on what the first was on. What it reads, what it asks and what stood in the way is said in a note at it.
 * From the first press on it is over once its person turns to something else, presses Escape, or has the page be another size or scroll the button elsewhere: whatever is still read counts for nothing, and the next press is a first one.
 */
export function sure<Seen = undefined>(label: string, run: (seen: Seen) => unknown, { comes, reads = "One moment…", look }: Asks<Seen> = {}): HTMLButtonElement {
  /** The first press there was, with what the second does it to once that is asked for. */
  let first: { note: HTMLElement; at: DOMRect; asks?: { seen: Seen } } | undefined;
  const settle = () => {
    if (!first) return;
    first.note.remove();
    first = undefined;
    removeEventListener("resize", settle);
    removeEventListener("scroll", scrolled, true);
    for (const name of ["aria-label", "aria-describedby"]) made.removeAttribute(name);
    made.classList.remove("sure");
  };
  // A scroll is told of after it was, so one that ended before the press is told of after it.
  const scrolled = onceScrolled(() => {
    const { left, top } = made.getBoundingClientRect();
    if (left !== first?.at.left || top !== first.at.top) settle();
  });
  const begins = () => {
    settle();
    const id = `asks-${++notes}`;
    const note = el("div", { class: "asks", id, role: "status", popover: "manual" });
    made.parentElement?.append(note);
    note.showPopover();
    made.setAttribute("aria-describedby", id);
    addEventListener("resize", settle);
    addEventListener("scroll", scrolled, true);
    return (first = { note, at: made.getBoundingClientRect() });
  };
  const made = button(label, async () => {
    if (first?.asks) {
      const { seen } = first.asks;
      settle();
      return run(seen);
    }
    // Some browsers give a button that is pressed no focus, and so could never tell that it lost it.
    focuses(made, { preventScroll: true });
    const mine: NonNullable<typeof first> = begins();
    const says = (...parts: Child[]) => {
      mine.note.replaceChildren(...parts.filter((part) => part !== undefined && part !== false));
      places(mine.note, made);
    };
    let found: Found<Seen> | undefined = { label, seen: undefined as Seen, comes };
    if (look) {
      says(reads);
      found = await look();
      // Another press, or its person's turning away, was the end of this one.
      if (first !== mine) return;
      if (!found) return settle();
      if ("trouble" in found) return says(found.trouble);
      if ("instead" in found) {
        settle();
        return found.instead();
      }
    }
    const asks = `${found.label}: press again`;
    says(el("strong", {}, asks), found.comes);
    mine.asks = { seen: found.seen };
    made.setAttribute("aria-label", asks);
    made.classList.add("sure");
  });
  made.addEventListener("blur", settle);
  made.addEventListener("keydown", (event) => {
    // A key that is held down is one press, however often it is told.
    if (event.repeat && (event.key === "Enter" || event.key === " ")) return event.preventDefault();
    if (!first) return;
    const { note } = first;
    const move = note.scrollHeight > note.clientHeight ? MOVES[event.key] : undefined;
    if (move) {
      event.preventDefault();
      note.scrollBy(0, move(note.clientHeight));
    }
    if (event.key !== "Escape") return;
    event.stopPropagation();
    settle();
  });
  return made;
}

/** The folds that are open, whose panels lie over what is beneath. */
const afloat = new Set<HTMLDetailsElement>();
/** Whoever waits for something to be uncovered. */
const waiting = new Set<() => void>();

/** Whether anything of the page's own lies over `element`: the list of threads, which has all that it covers inert, or a panel that floats. */
export function isCovered(element: Element): boolean {
  for (let at: Element | null = element; at; at = at.parentElement) if ((at as HTMLElement).inert) return true;
  const under = element.getBoundingClientRect();
  // One that went with its page never says that it closed.
  for (const folded of [...afloat]) if (!folded.isConnected) afloat.delete(folded);
  return [...afloat].some((folded) => {
    const over = (folded.children[1] as Element).getBoundingClientRect();
    // One that is closing is told of a moment later.
    return !folded.open || (over.left < under.right && over.right > under.left && over.top < under.bottom && over.bottom > under.top);
  });
}

/** Something that lay over the page is gone. */
export function uncovers(): void {
  for (const hears of [...waiting]) hears();
}

/** Tells `hears` whenever something is uncovered. Returns what ends the telling. */
export function uncovered(hears: () => void): () => void {
  waiting.add(hears);
  return () => void waiting.delete(hears);
}

/** Closes a fold whose panel floats, for whoever is still in it: the focus goes back to what opens it. */
export function shut(folded: HTMLDetailsElement): void {
  if (!folded.open) return;
  folded.open = false;
  focuses(folded.children[0] as HTMLElement);
}

/**
 * What hears that something was scrolled, and has `looks` measure where it is by then: in the frame that is drawn of it, and never as the scroll is told.
 * WebKit holds the line of whoever reads further up as something above them gets another height, and ends that for good in whatever is measured while its
 * scroll is told and something in it waits to be laid out.
 */
export const onceScrolled = (looks: () => void) => (): void => void requestAnimationFrame(() => looks());

/** A fold whose panel floats over what is beside it: Escape closes it, and so does the focus going on to something else. */
export function floating(folded: HTMLDetailsElement): HTMLDetailsElement {
  folded.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || !folded.open) return;
    event.stopPropagation();
    shut(folded);
  });
  folded.addEventListener("focusout", ({ relatedTarget }) => {
    if (relatedTarget && !folded.contains(relatedTarget as Node)) folded.open = false;
  });
  folded.addEventListener("toggle", () => {
    if (folded.open) return void afloat.add(folded);
    if (afloat.delete(folded)) uncovers();
  });
  return folded;
}

/** What is on a screen, and what ends with it. */
export interface View {
  element: HTMLElement;
  end?(): void;
  /** The home is in reach, or out of it, and may have begun again since. */
  reach?(live: boolean, restarted: boolean): void;
  /** A call was handed back that is said on this page, or the one that was is gone with its session: the page says so in place, and nothing else of it moves. */
  handed?(): void;
  /** Its person signed for the program of this name as they set it up here, and it is there now: they go on with that. */
  added?(program: string): void;
  /** Reads anew what the page lists, where it stands and with all that was typed beside it left alone. Answers whether that is all it shows of the home. */
  anew?(): boolean;
}
