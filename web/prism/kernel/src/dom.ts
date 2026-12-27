// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's whole way of making markup: elements, attributes and text.
// Nothing here reads HTML, so a string is only ever shown as what it says.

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

/** A button that does `press`, and is no form's to send unless it says so. */
export function button(label: string, press: (event: MouseEvent) => void, attributes: Record<string, string> = {}): HTMLButtonElement {
  const made = el("button", { type: "button", ...attributes }, label);
  made.addEventListener("click", press);
  return made;
}

/** Keeps Tab inside `within`, going round its controls. */
export function trapFocus(within: HTMLElement, controls: () => HTMLElement[]): void {
  within.addEventListener("keydown", (event) => {
    if (event.key !== "Tab") return;
    const held = controls();
    const at = held.indexOf(document.activeElement as HTMLElement);
    event.preventDefault();
    held[(at + (event.shiftKey ? held.length - 1 : 1)) % held.length]?.focus();
  });
}
