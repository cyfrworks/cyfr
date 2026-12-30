// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's whole way of making markup: elements, attributes and
// text. Nothing here reads HTML, and what could run or load something
// is no attribute it sets: what comes from a person, an Aqua or a stranger
// is shown as what it says.

import { type SymbolName, symbol } from "./icons.ts";

export type Child = Node | string | false | undefined;

/** What an attribute may not be: a handler, or an address a page follows by itself. */
const NEVER = /^(?:on|href$|src|action$|formaction$|style$|data$|xlink:)/i;

export function el<Tag extends keyof HTMLElementTagNameMap>(tag: Tag, attributes: Record<string, string | undefined> = {}, ...children: Child[]): HTMLElementTagNameMap[Tag] {
  const made = document.createElement(tag);
  for (const [name, value] of Object.entries(attributes)) {
    if (NEVER.test(name)) throw new TypeError(`${name} is not set here`);
    if (value !== undefined) made.setAttribute(name, value);
  }
  made.append(...children.filter((child) => child !== undefined && child !== false));
  return made;
}

export function button(label: string, run: () => unknown, attributes: Record<string, string | undefined> = {}): HTMLButtonElement {
  const made = el("button", { type: "button", ...attributes }, label);
  made.addEventListener("click", () => void run());
  return made;
}

/** A button that is a picture: what it does is its name, and no text of the page's. */
export function icon(name: string, picture: SymbolName, run: () => unknown): HTMLButtonElement {
  const made = button("", run, { class: "icon", "aria-label": name, title: name });
  made.append(symbol(picture));
  return made;
}

/** A copy affordance whose icon is drawn by the application stylesheet. */
export const copyButton = (name: string, run: () => unknown): HTMLButtonElement =>
  button("", run, { class: "icon copy", "aria-label": name, title: "Copy" });

/** How wide a note may be, to be read well, and what it keeps clear of the edges. */
const NOTE = { widest: 480, clear: 8 };

/** Puts `note` at `made`, over what is there: beneath it, or above where there is no room, and to the side that has more. Nothing on the page moves by it. */
function places(note: HTMLElement, made: HTMLElement): void {
  const on = made.parentElement as HTMLElement;
  on.append(note);
  const { left, right, top, bottom } = made.getBoundingClientRect();
  // What can be seen of the page that scrolls it, without its scrollbars.
  const page = made.closest(".page") ?? document.documentElement;
  const seen = page.getBoundingClientRect();
  const [from, to] = [Math.max(seen.left, 0), Math.max(seen.left, 0) + page.clientWidth];
  const isEnd = left + right > from + to;
  note.style.maxWidth = `${Math.min(NOTE.widest, (isEnd ? right - from : to - left) - NOTE.clear)}px`;
  if (isEnd) note.style.right = `${on.offsetWidth - made.offsetLeft - made.offsetWidth}px`;
  else note.style.left = `${made.offsetLeft}px`;
  const needs = note.offsetHeight + NOTE.clear;
  const isOver = bottom + needs > Math.min(seen.bottom, innerHeight) && top - needs > Math.max(seen.top, 0);
  if (isOver) note.style.bottom = `${on.offsetHeight - made.offsetTop}px`;
  else note.style.top = `${made.offsetTop + made.offsetHeight}px`;
}

/**
 * A button for what cannot be taken back: it asks once more in its own place, and goes on asking until its person presses it again, turns to something else or has the page be another size. A sandboxed page has no dialog to ask in.
 * It stays as it is where it is, so that the second press is on what the first was on: that it asks, and what `comes` of it, is said in a note at it.
 * With `look` the first press reads what would be done, which the note then says with what `comes` of that, and the second does it to what was `seen` then.
 */
export function sure<Seen = undefined>(label: string, run: (seen: Seen) => unknown, look?: () => Promise<{ label: string; seen: Seen; comes?: Child } | undefined>, comes?: Child): HTMLButtonElement {
  let asks: { seen: Seen; note: HTMLElement } | undefined;
  /** Which look is the last: an older one, or one whose person has turned away, asks nothing. */
  let looks = 0;
  const settle = () => {
    asks?.note.remove();
    removeEventListener("resize", settle);
    asks = undefined;
    looks++;
    made.removeAttribute("aria-label");
    made.classList.remove("sure");
  };
  const ask = (label: string, seen: Seen, comes: Child) => {
    const says = `${label}: press again`;
    const note = el("div", { class: "asks", role: "status" }, el("strong", {}, says), comes);
    asks = { seen, note };
    made.setAttribute("aria-label", says);
    made.classList.add("sure");
    places(note, made);
    // It lies where it was put, and the button may be elsewhere by then.
    addEventListener("resize", settle);
  };
  const made = button(label, async () => {
    if (asks) {
      const { seen } = asks;
      settle();
      return run(seen);
    }
    // Some browsers give a button that is pressed no focus, and so could never tell that it lost it.
    made.focus();
    if (!look) return ask(label, undefined as Seen, comes);
    const mine = ++looks;
    const found = await look();
    if (found && mine === looks) ask(found.label, found.seen, found.comes);
  });
  made.addEventListener("blur", settle);
  return made;
}

/** A fold whose panel floats over what is beside it: Escape closes it, and so does the focus going on to something else. */
export function floating(folded: HTMLDetailsElement): HTMLDetailsElement {
  folded.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || !folded.open) return;
    event.stopPropagation();
    folded.open = false;
    (folded.children[0] as HTMLElement).focus();
  });
  folded.addEventListener("focusout", ({ relatedTarget }) => {
    if (relatedTarget && !folded.contains(relatedTarget as Node)) folded.open = false;
  });
  return folded;
}

/** What is on a screen, and what ends with it. */
export interface View {
  element: HTMLElement;
  end?(): void;
  /** The home is in reach, or out of it, and may have begun again since. */
  reach?(live: boolean, restarted: boolean): void;
}
