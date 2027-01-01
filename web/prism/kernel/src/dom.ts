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

/** Keeps Tab inside `within`, going round its controls: from none of them to the first, and backwards to the last. */
export function trapFocus(within: HTMLElement, controls: () => HTMLElement[]): void {
  within.addEventListener("keydown", (event) => {
    if (!isTab(event)) return;
    const held = controls();
    const at = held.indexOf(document.activeElement as HTMLElement);
    event.preventDefault();
    held[(event.shiftKey ? Math.max(at, 0) + held.length - 1 : at + 1) % held.length]?.focus();
  });
}
