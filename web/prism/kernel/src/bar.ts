// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's bar: one question at a time, asked where no frame draws.
// What a lower ring may only do by its person's click is done by a click
// here, and here alone.

import { GUARD_MS } from "./cards.ts";
import { el } from "./dom.ts";

export class Bar {
  readonly element = el("aside", { "aria-label": "Your CYFR asks", "aria-live": "polite", hidden: "" });
  /** Ends the question that stands, answered or not. */
  #end: ((yes?: boolean) => void) | undefined;

  /**
   * Asks `question`, which `act` says yes to. A question that stands is
   * answered no first: one is asked at a time. `done` hears the answer
   * within the click that gave it. Returns what takes the question back,
   * with no answer.
   */
  ask(question: (Node | string)[], act: HTMLElement, done: (yes: boolean) => void): () => void {
    this.#end?.(false);
    const end = (yes?: boolean) => {
      if (this.#end !== end) return;
      this.#end = undefined;
      this.element.hidden = true;
      if (yes !== undefined) done(yes);
    };
    this.#end = end;
    // A click meant for what stood here before is no answer to this.
    const armedAt = performance.now() + GUARD_MS;
    act.addEventListener("click", (event) => (performance.now() < armedAt ? event.preventDefault() : end(true)));
    const cancel = el("button", { type: "button" }, "Cancel");
    cancel.addEventListener("click", () => end(false));
    this.element.replaceChildren(el("p", {}, ...question), cancel, act);
    this.element.hidden = false;
    return () => end();
  }

  /** Asks whether to open `url` in a tab of its own, naming the host it goes to. */
  link(url: string, done: (yes: boolean) => void): () => void {
    const act = el("a", { href: url, target: "_blank", rel: "noopener noreferrer" }, "Open");
    return this.ask(["Open ", el("strong", {}, new URL(url).host), " in a new tab?"], act, done);
  }
}
