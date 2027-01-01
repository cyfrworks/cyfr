// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What holds for whatever its person is asked, a card or a form alike, for
// as long as it stands: the keyboard is the dialog's that is open, all waits
// anew where something of it moves, and what a press does nothing to yet
// looks so.

import { takesFocus } from "./dom.ts";
import type { Guard } from "./guard.ts";

export class Asking {
  readonly #guard: Guard;
  #dialogs: readonly HTMLDialogElement[] = [];
  readonly #beside: () => HTMLElement | undefined;
  readonly #closed: () => void;
  /** What had the focus last in each of the dialogs. */
  readonly #held = new Map<HTMLElement, HTMLElement>();
  /** The control the focus was taken from for the dialog while it could not have it, and gets again once it can. */
  #lent: HTMLElement | undefined;
  /** What its person is asked with, and where each of its controls stood when that was last looked at. */
  #stood: [on: HTMLElement | undefined, at: string] = [undefined, ""];
  /** Whether something of the dialog that is open had the focus when that was last looked at. */
  within = false;

  /** `dialogs` are those its person is asked in, the topmost first, and `beside` is what else asks them while none is open. `closed` hears once one has closed. */
  constructor(guard: Guard, dialogs: readonly HTMLDialogElement[], beside: () => HTMLElement | undefined, closed: () => void) {
    [this.#guard, this.#beside, this.#closed] = [guard, beside, closed];
    guard.shows = () => this.#marks();
    for (const dialog of dialogs) this.watch(dialog);
  }

  /** Its person may be asked in `dialog` too, beneath those there are. */
  watch(dialog: HTMLDialogElement): void {
    this.#dialogs = [...this.#dialogs, dialog];
    dialog.addEventListener("focusin", ({ target }) => {
      if (target !== dialog) this.#lent = undefined;
      this.#held.set(dialog, target as HTMLElement);
      this.within = true;
    });
    // What had the focus in a dialog is kept while the dialog is open, and no longer.
    dialog.addEventListener("close", () => {
      if (!dialog.open) this.#held.delete(dialog);
      this.#lent = undefined;
      this.#stays();
      this.#closed();
    });
    // Whatever is changed in a dialog is looked at in the same step, before the page hears of anything else.
    new MutationObserver(() => (this.#stays(), this.moves())).observe(dialog, { subtree: true, childList: true, attributes: true, attributeFilter: ["disabled", "hidden"] });
  }

  /** `dialog` is gone: nobody is asked in it any more. */
  leave(dialog: HTMLDialogElement): void {
    this.#dialogs = this.#dialogs.filter((one) => one !== dialog);
    this.#held.delete(dialog);
  }

  /** The dialog that is open and on top. */
  get dialog(): HTMLDialogElement | undefined {
    return this.#dialogs.find(({ open }) => open);
  }

  /** What had the focus is forgotten: nobody is asked any more. */
  clear(): void {
    this.#held.clear();
  }

  /** Looks again, as is done again and again while the page stands: time passes by itself, and so may a control move. */
  looks(): void {
    this.within = this.dialog?.contains(document.activeElement) === true;
    this.moves();
    this.#marks();
  }

  /** Gives the focus back to where it was in the dialog that is open, or to the dialog where that takes none any more. */
  back(): void {
    const { dialog } = this;
    const was = dialog && this.#held.get(dialog);
    (was && dialog.contains(was) && takesFocus(was) ? was : dialog)?.focus();
  }

  /**
   * Has all wait anew where a control of what is asked stands elsewhere than
   * it did, whatever moved it: a press that was meant for one would fall on
   * the next. It is looked at in the step that changes anything there, before
   * a press can come, and again and again for what changes nothing of the
   * page, as a font that has come. How far a dialog is scrolled is its
   * person's doing, and no move.
   */
  moves(): void {
    const on = this.dialog ?? this.#beside();
    const place = ({ offsetLeft, offsetTop, offsetWidth, offsetHeight }: HTMLElement) => [offsetLeft, offsetTop, offsetWidth, offsetHeight].join();
    const { x, y } = on?.getBoundingClientRect() ?? {};
    const at = on ? [x, y, place(on), ...[...on.querySelectorAll<HTMLElement>("input, select, textarea, button, a")].map(place)].join(" ") : "";
    if (on === this.#stood[0] && at !== this.#stood[1]) this.#guard.arm();
    this.#stood = [on, at];
  }

  /** Shows what the guard holds back, and decides nothing of it. */
  #marks(): void {
    const now = this.#guard.held.join(" ");
    if (document.body.getAttribute("data-held") !== now) document.body.setAttribute("data-held", now);
  }

  /**
   * While a dialog is open, something of it has the focus. Where the control
   * that had it is disabled, hidden, taken away or drawn anew, the dialog
   * itself has it from that step on, before anything else is heard: a browser
   * would leave it with the page, which reads as a frame that took it once
   * another window has had the focus for a moment. No other control has it by
   * itself: Return would press what its person did not turn to. Tab goes on
   * from where the one stood, and that has it again as soon as it can. A frame
   * that has the focus is left to be seen.
   */
  #stays(): void {
    const { dialog } = this;
    if (!dialog) return;
    const at = document.activeElement;
    if (this.#lent && at === dialog && dialog.contains(this.#lent) && takesFocus(this.#lent)) return void this.#lent.focus({ preventScroll: true });
    const was = this.#held.get(dialog);
    if (!was || was === dialog || (dialog.contains(was) && takesFocus(was))) return;
    if (at && at !== was && at !== document.body) return;
    this.#lent = was;
    dialog.focus({ preventScroll: true });
  }
}
