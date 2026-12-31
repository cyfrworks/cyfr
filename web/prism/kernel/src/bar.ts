// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's bar: one question at a time, asked where no frame draws.
// What the application may only do by its person's click is done by a click
// here, and here alone.

import type { Guard } from "./cards.ts";
import { el } from "./dom.ts";

export class Bar {
  readonly element = el("aside", { "aria-label": "Your CYFR asks", "aria-live": "polite", hidden: "" });
  readonly #guard: Guard;
  readonly #busy: () => boolean;
  readonly #back: () => void;
  /** Takes back the question that stands. */
  #cancel = () => {};
  /** Says in a question that its yes waits, while the kernel does not know who is signed in: no line says so where no card or form is open. */
  readonly #unsure = el("small", { role: "status" });

  /** `busy` says whether a card or a form is open: nothing is asked beneath one. `back` gives the application the focus that a question had. */
  constructor(guard: Guard, busy: () => boolean, back: () => void) {
    [this.#guard, this.#busy, this.#back] = [guard, busy, back];
    // Escape that was held down before the question came is none of its.
    this.element.addEventListener("keydown", ({ key, repeat }) => {
      if (key === "Escape" && !repeat) this.#cancel();
    });
  }

  /** Whether a question stands. It stands until it is answered or taken back, and no other takes its place: what its person reads is what they answer. */
  get asks(): boolean {
    return !this.element.hidden;
  }

  /**
   * Asks `question`, which `act` says yes to, unless something else is
   * asked: that is a no. `done` hears the answer within the click that gave
   * it. *Cancel* has the focus as it is asked, so that the keys reach it, and
   * Escape in the bar is *Cancel*. Returns what takes the question back as a
   * cancellation.
   */
  ask(question: (Node | string)[], act: HTMLElement, done: (yes: boolean) => void): () => void {
    if (this.asks || this.#busy()) return done(false), () => {};
    let over = false;
    const end = (yes: boolean) => {
      if (over) return;
      over = true;
      const { activeElement } = document;
      const had = this.element.contains(activeElement);
      this.element.hidden = true;
      done(yes);
      // What is hidden keeps the focus for a moment in some browsers: it is let go of here.
      if (had) (activeElement as HTMLElement).blur();
      this.#back();
    };
    this.#cancel = () => end(false);
    this.#guard.arm();
    this.#guard.on(act, () => end(true));
    const cancel = this.#guard.button("Cancel", this.#cancel, {}, "nothing");
    this.element.replaceChildren(el("p", {}, ...question, this.#unsure), cancel, act);
    this.element.hidden = false;
    cancel.focus();
    return this.#cancel;
  }

  /** Whether the kernel knows who is signed in, as its guard is told it: what says yes here waits for that. */
  sure(is: boolean): void {
    this.#unsure.textContent = is ? "" : " This waits until your CYFR says who is signed in.";
  }

  /** Asks whether to open `url` in a tab of its own, naming the host it goes to. */
  link(url: string, done: (yes: boolean) => void): () => void {
    const act = el("a", { href: url, target: "_blank", rel: "noopener noreferrer" }, "Open");
    return this.ask(["Open ", el("strong", {}, new URL(url).host), " in a new tab?"], act, done);
  }
}
