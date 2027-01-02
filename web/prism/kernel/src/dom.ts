// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's whole way of making markup: elements, attributes and text.
// Nothing here reads HTML, so a string is only ever shown as what it says.

import { isTab } from "../../shared/src/keys.ts";

export function el<Tag extends keyof HTMLElementTagNameMap>(
  tag: Tag,
  attributes: Record<string, string> = {},
  ...children: (Node | string)[]
): HTMLElementTagNameMap[Tag] {
  const made = document.createElement(tag);
  for (const [name, value] of Object.entries(attributes)) made.setAttribute(name, value);
  made.append(...children);
  return made;
}

/** Whether `control` may have the keyboard: it is there to be seen, and takes a press. */
export const takesFocus = (control: HTMLElement & { disabled?: boolean }): boolean => !control.disabled && control.checkVisibility();

/**
 * Keeps Tab inside `within`, going round each control that may have the keyboard, and what opens or closes a part of the
 * page: from none of them to the first, and backwards to the last. Where the one that had it may have it no more, and
 * `within` has it since (asking.ts), Tab goes on from where that one stood.
 */
export function trapFocus(within: HTMLElement): void {
  // A box that scrolls is one of them, where it says so: whoever has the keyboard alone reads all of it by its keys.
  const reached = () => [...within.querySelectorAll<HTMLElement>('input, select, textarea, button, summary, [tabindex="0"]')].filter(takesFocus);
  /** What Tab went round as one of them got the keyboard last, and which of them that was. */
  let [round, stood]: [HTMLElement[], number] = [[], 0];
  within.addEventListener("focusin", ({ target }) => {
    if (target === within) return;
    round = reached();
    stood = Math.max(round.indexOf(target as HTMLElement), 0);
  });
  within.addEventListener("keydown", (event) => {
    if (!isTab(event)) return;
    event.preventDefault();
    const now = reached();
    const at = now.indexOf(document.activeElement as HTMLElement);
    // What stood after the one that is gone is in its place now. Where another page took the place of that one, it begins anew.
    const from = at >= 0 ? at : now.some((one) => round.includes(one)) ? Math.min(stood, now.length) : 0;
    now[(event.shiftKey ? from + now.length - 1 : at >= 0 ? from + 1 : from) % now.length]?.focus();
  });
}

/** How long what passes stands, and the moment after the page is there at which it is said: so it reaches whoever hears the page, and is not lost in the page's own coming. */
const PASSES_MS = 6000;
const SAID_MS = 300;
/** What passes: a line that says `says` once the page is there, and goes by itself. It is said politely, and stands over the page, not in it. `after` is the clock it goes by. */
export function passing(says: string, after: (ms: number, run: () => void) => unknown = (ms, run) => setTimeout(run, ms)): HTMLElement {
  const made = el("p", { class: "passing", role: "status" });
  after(SAID_MS, () => void (made.textContent = says));
  after(SAID_MS + PASSES_MS, () => void (made.textContent = ""));
  return made;
}
