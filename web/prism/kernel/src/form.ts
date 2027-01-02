// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The dialog a form of the kernel's stands in, one at a time, in the top
// layer that no frame can draw over. What is typed in it is typed to the
// kernel alone, and is gone when it closes. What a form asks and where that
// goes is for whoever shows it.

import { el, trapFocus } from "./dom.ts";
import type { Guard } from "./guard.ts";
import { NOT_KEPT, type Outcome } from "./outcome.ts";
import { refused } from "./wire/rejection.ts";

/** What is said while the home is out of reach. */
export const RECONNECTS = "Reconnecting…";

/** What is said while something that was asked for is being done, and the page it was asked from is gone. */
export const AT_WORK = "This CYFR is working on it…";

/** What is said, after how, before a form is closed with what its person typed in it. */
const GOES = "again to discard what you typed.";

/** What became of a form: done, waiting for a signature, or closed. */
export type Filled = { state: "done" | "signing" | "closed" };

type Control = HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement | HTMLButtonElement;
/** How a page that stands is dressed: which of the desktop app's own it is, and what is over its title and under its words. */
type Dressed = { face: string; above: () => HTMLElement[]; below: () => HTMLElement[] };

let count = 0;
/** `control` under what it is called. */
export const field = (label: string, control: HTMLElement) => el("label", {}, el("span", {}, label), control);
/** The same, with what it holds whatever is filled in to, and what it means to leave it empty. */
export const told = (label: string, control: HTMLElement, says: string) => {
  const id = `told-${++count}`;
  control.setAttribute("aria-describedby", id);
  return el("div", { class: "told" }, field(label, control), el("small", { id }, says));
};

/** A field for one line of text, which nothing but its person fills in. */
export const line = (attributes: Record<string, string> = {}) => el("input", { autocomplete: "off", ...attributes });
/**
 * The one field for a secret: no keyboard learns it, nothing checks how it is spelled, and a screen reader hears that it
 * is hidden. A browser offers to keep a password whatever else its field says, and never a code that is good for one
 * time, so that is what this one is called there. The app's own window offers nothing (`inApp`).
 */
export const hidden = (inApp = false) => line({ type: "password", required: "", autocomplete: inApp ? "off" : "one-time-code", autocorrect: "off", autocapitalize: "none", spellcheck: "false" });

export class FormDialog {
  readonly dialog = el("dialog", { class: "form", tabindex: "-1", "aria-labelledby": "form-title", "aria-describedby": "form-whose" });
  /** What became of the last thing the open form asked. */
  readonly status = el("p", { class: "status", role: "status" });
  /** What the kernel says of itself while a form is open: nothing of what the form asked. */
  readonly notice = el("div", { class: "notice", role: "status", hidden: "" });
  /** Which CYFR asks, and of which account: the kernel's own line, above whatever a form says. */
  readonly whose = el("div", { class: "whose", id: "form-whose", role: "status" });
  readonly guard: Guard;
  /** A form is shown, now. */
  readonly #shown: () => void;
  /** The form that is open, and who waits to hear how it ends. What a form began is finished only while it is this one. */
  #open: { form: HTMLFormElement; resolve(filled: Filled): void; says: boolean; kept?: true; /** What its person closes it by, and what they typed in it. */ closes: string; typed: Set<HTMLInputElement | HTMLTextAreaElement> } | undefined;
  /** What stands there of something that goes on and that its person closes by nothing, as it is said: it stays until whoever shows it has it go. */
  #stays: [title: string, ...sentences: string[]] | undefined;
  /** How a page of the desktop app's own that stands so is dressed: which it is, and what is over its title and under its words, made anew each time it is shown. */
  #dressed: Dressed | undefined;

  /** Hears that its person is done with what stands there, where that goes by another's word. */
  readonly #leaves: (() => void) | undefined;
  #left = false;

  /**
   * `shown` hears of every form as it is shown. Where a host behind this page decides when a form goes, `leaves` hears
   * each time that its person is done with one: it stands as it is, with nothing typed in it and taking nothing more,
   * until another is asked or the host has it go (`goes`).
   */
  constructor(guard: Guard, shown: () => void, leaves?: () => void) {
    [this.guard, this.#shown, this.#leaves] = [guard, shown, leaves];
    // A browser says a form closed after the fact: by then another may be open, and this is not its end.
    // A second Escape closes a dialog whatever its page says: the word that something is at work comes straight back.
    this.dialog.addEventListener("close", () => {
      if (this.dialog.open) return;
      if (this.#stays) return this.#standsAs(this.#dressed, ...this.#stays);
      const keeps = this.#keeps() || this.#tells();
      if (keeps || this.#left || (this.#leaves && this.#open)) this.dialog.showModal();
      if (!keeps && !this.#left) this.end();
    });
    // Escape closes a form before the browser says so: it is ended as it is pressed, and what it began goes no further.
    this.dialog.addEventListener("cancel", (event) => {
      // One that is held closes nothing more: each repeat of it comes here.
      const stays = this.#stays !== undefined || this.guard.repeats || this.#unread() || this.#tells();
      // A browser does not let every Escape be held back, and says that the dialog closed only later: what Escape came to is kept then, whatever the time is by then.
      if (stays && this.#open) this.#open.kept = true;
      if (stays || this.#leaves) event.preventDefault();
      if (!stays) this.end();
    });
    trapFocus(this.dialog);
  }

  readonly #controls = () => [...this.dialog.querySelectorAll<Control>("input, select, textarea, button")];

  /**
   * Whether what stands there is a word of the kernel's that only just came: one with nothing to send, within the
   * guard's time of its coming. Nothing that was begun before it could be read closes it, by whatever key: not Escape
   * that was on its way to what stood there before, and not Enter or Space on its `Close`, which waits for the guard
   * too. It may be all that is ever said of how something ended, or a token that is shown this once. Nor does Escape
   * that was meant for the system's own window close whatever stands here then.
   */
  #unread(): boolean {
    return this.#open !== undefined && (this.guard.lent || (this.#open.says && this.guard.holds));
  }

  /** Whether the open form holds something its person typed. */
  #isTyped(): boolean {
    const open = this.#open;
    return open !== undefined && [...open.typed].some((field) => open.form.contains(field) && field.value !== "");
  }

  /** Whether its person is at a field of the open form: what they left in one stands there without them. */
  get isAtField(): boolean {
    const fields = this.#open?.form.querySelectorAll<HTMLElement>("input, select, textarea") ?? [];
    return [...fields].some((field) => field === document.activeElement);
  }

  /** Whether it stands there that what they typed goes with the form at the next press. */
  #isTold(): boolean {
    return this.status.textContent?.endsWith(GOES) === true;
  }

  /** What stands in `field` its person typed in the page that this one takes the place of. */
  typed(field: HTMLInputElement): void {
    this.#open?.typed.add(field);
  }

  /** Whether what its person typed would go with the form now, and they are not told so. */
  get untold(): boolean {
    return this.#isTyped() && !this.#isTold();
  }

  /** Tells its person that what they typed goes with the form they are about to close, and answers whether it stays. The next press closes it, once those words have stood for the guard's time: two that are meant as one do not. None closes it that does not find them there. */
  #tells(how = `Press ${this.#open?.closes}`): boolean {
    if (!this.#isTyped()) return false;
    if (this.#isTold()) return this.guard.holds;
    this.status.textContent = `${how} ${GOES}`;
    this.guard.arm();
    return true;
  }

  /** Its person goes on with the form: that the next press closes it is so no more, and is said no more. Whatever else is said there stands. */
  #goesOn(): void {
    if (this.#open && this.#isTold()) this.status.textContent = "";
  }

  /** Its person is about to close the window that the form stands in. */
  leaves(): void {
    if (this.#open && !this.#tells("Close this window")) this.end();
  }

  /** Whether the dialog that a browser closed is opened again: over what an Escape came to that was held back, once, or a word that only just came. */
  #keeps(): boolean {
    const kept = this.#open?.kept === true;
    if (this.#open) delete this.#open.kept;
    return kept || this.#unread();
  }

  /**
   * Says that what was signed for is being done, until it is said how it ended or it is at rest (`rests`). Its person
   * closes it by nothing: what they went on to meanwhile would be in the way of how it ended, or have a card over it.
   * While the home is out of reach it says that, as the bar does, and not that anything is done.
   */
  works(is: { publishes: boolean; lost: boolean }): void {
    this.stands(is.lost ? RECONNECTS : AT_WORK, "The result shows here.", ...(is.publishes && !is.lost ? ["Publishing can take a few minutes. Keep this tab open: you can continue in another."] : []));
  }

  /** Says something that goes on and that its person cannot call off. It has no key, a second Escape brings it straight back, and it stays until something else is shown or it is ended. */
  stands(title: string, ...sentences: string[]): void {
    this.#standsAs(undefined, title, ...sentences);
  }

  /** The same, as a page of the desktop app's own: `face` says which, and what is drawn over its title and under its words says nothing and takes no press. */
  standsAs(dressed: Dressed, title: string, ...sentences: string[]): void {
    this.#standsAs(dressed, title, ...sentences);
  }

  #standsAs(dressed: Dressed | undefined, title: string, ...sentences: string[]): void {
    this.end("closed", false);
    this.#faces(dressed?.face);
    [this.#stays, this.#dressed] = [[title, ...sentences], dressed];
    this.dialog.setAttribute("aria-busy", "true");
    this.dialog.replaceChildren(this.whose, ...(dressed?.above() ?? []), el("h2", { id: "form-title" }, title), ...sentences.map((sentence) => el("p", { class: "lead" }, sentence)), ...(dressed?.below() ?? []), this.notice);
    if (!this.dialog.open) this.dialog.showModal();
    this.#shown();
  }

  /** Which page of the desktop app's own stands there, for how it is laid out: none, for any other form. Whether the system asks over it, in a window of its own. And what it is called for whoever hears it, where its title does not say what it is for: by its title, else. */
  #faces(face: string | undefined, under = false, names?: string): void {
    for (const [name, is] of [["data-face", face], ["data-under", under ? "" : undefined], ["aria-label", names], ["aria-labelledby", names === undefined ? "form-title" : undefined]] as const) {
      if (is === undefined) this.dialog.removeAttribute(name);
      else this.dialog.setAttribute(name, is);
    }
  }

  /** What was signed for is at work no longer, and nothing is said of how it ended. */
  rests(): void {
    if (this.#stays) this.end();
  }

  /** Whether its person is done with what stands there, and it has not gone yet. */
  get left(): boolean {
    return this.#left;
  }

  /** The form that is open: whoever waited for something asks whether it still is. */
  get open(): HTMLFormElement | undefined {
    return this.#open?.form;
  }

  /**
   * Shows a page of the kernel's own with `fields` in it, which `submit` sends where there is anything to send, and
   * resolves to how it ended. `next` is what there is to do after it, and `sends` and `closes` what its two keys are
   * called where that is said better than *Continue*, *Cancel* and *Close*. `onward` says that going on gives nothing
   * away, as what there is to do after something never does, and `callsOff` that closing it calls off what is under way,
   * as it does wherever a page with nothing to send has a word of its own for that. Where whoever asked for it calls it
   * off (`called`), it closes. A page of the desktop app's own says which it is (`face`), for how it is laid out, may
   * have something stand over its title (`above`) and after its answers (`below`), which comes after them for the
   * keyboard too, is called by what it is for where its title greets or says what happened (`names`), and is one that is
   * looked at before anything is typed in it where it says so (`reads`): the dialog
   * has the focus then, and no field. What else one may press there as well as what closes it stands `beside` that.
   */
  ask(title: string, sentence: string, fields: HTMLElement[], submit?: (live: () => boolean) => Promise<Outcome>, { called, next, sends = "Continue", closes = submit ? "Cancel" : "Close", onward = next !== undefined, callsOff = !submit && closes !== "Close", face, under = false, names, above = [], below = [], beside = [], reads = false }: { called?: AbortSignal | undefined; next?: [label: string, go: () => void] | undefined; sends?: string; closes?: string; onward?: boolean; callsOff?: boolean; face?: string; under?: boolean; names?: string; above?: HTMLElement[]; below?: HTMLElement[]; beside?: HTMLElement[]; reads?: boolean } = {}): Promise<Filled> {
    this.end("closed", false);
    this.#faces(face, under, names);
    this.#left = false;
    this.status.textContent = "";
    const live = () => this.#open?.form === form && this.dialog.open;
    called?.addEventListener("abort", () => void (live() && this.end()));
    // A page of the desktop app's own has no key that only closes it: the window's own button does that, and Escape.
    const isBare = face !== undefined && closes === "Close";
    // A page with nothing to send is only read, and may have the focus on a key as it comes: a key that was pressed at what stood there before presses neither, as Escape closes nothing then.
    const close = isBare ? undefined : this.guard.button(closes, () => void (live() && !this.#tells() && this.end()), { class: "safe" }, submit ? "nothing" : "guard");
    const send = el("button", { type: "submit", class: "approve" }, sends);
    const more = next ? [this.guard.button(...next, { class: "approve" }, "guard")] : submit ? [send] : [];
    // What came of a press stands with the answers, which stay in sight however long the form is.
    const form = el("form", { method: "dialog" }, ...fields, el("div", { class: "answers" }, this.status, ...beside, ...(close ? [close] : []), ...more), ...below);
    const typed = new Set<HTMLInputElement | HTMLTextAreaElement>();
    form.addEventListener("input", ({ target }) => {
      const field = target as HTMLInputElement | HTMLTextAreaElement;
      if (field.tagName.toLowerCase() === "select" || field.getAttribute("type") === "checkbox") return;
      typed.add(field);
      if (live()) this.#goesOn();
    });
    // A browser sends no form here: not for Enter that takes a word in a field, and not for anything else.
    form.addEventListener("submit", (event) => event.preventDefault());
    // A form is sent by a press of its key, or of Enter in one of its fields, where all it asks for is filled in, and by nothing else.
    this.guard.on(send, (event) => {
      event.preventDefault();
      if (!submit || send.disabled || !form.reportValidity()) return;
      this.#goesOn();
      // What is sent is what was there as it was sent: nothing is changed until it is answered, and only Cancel is pressed.
      const held = [...form.querySelectorAll<Control>("input, select, textarea, button")].filter((it) => it !== close && !it.disabled);
      for (const it of held) it.disabled = true;
      void submit(live).catch((): Outcome => ({ refusal: refused("internal", "not_done", "That couldn’t be done here. Nothing was sent.") })).then((outcome) => {
        // Its answer is this form's alone: one that was closed since hears nothing of it, and neither does the next.
        if (!live()) return;
        for (const it of held) it.disabled = false;
        if (!("refusal" in outcome)) return this.end("done");
        if (outcome.refusal.class === "confirmation_required") return this.end("signing");
        // Its card is there all the same, and was the end of what was typed for it.
        if (outcome.refusal.reason === NOT_KEPT) for (const it of form.querySelectorAll("input")) if (it.getAttribute("type") === "password") it.value = "";
        this.status.textContent = outcome.refusal.message;
      });
    }, "all", form);
    this.dialog.replaceChildren(this.whose, ...above, el("h2", { id: "form-title" }, title), ...(sentence ? [el("p", { class: "lead" }, sentence)] : []), form, this.notice);
    if (!this.dialog.open) this.dialog.showModal();
    this.#shown();
    // The first field has the focus, also in a dialog that stood open, and also where a key stands before that field, which a browser would give it to.
    const first = reads ? this.dialog : submit ? form.querySelectorAll<Control>("input, select, textarea")[0] : undefined;
    // With nothing to fill in the way on has it where that gives nothing away, and else what closes the page. What calls off something under way is pressed by nobody who only meant to go on: the dialog has it then.
    const key = onward ? more[0] : callsOff ? this.dialog : close;
    // One that has neither is looked at, as what has nothing to press is.
    // What is typed for the system's own window fills in nothing here and presses nothing: the dialog has it then.
    // It is not scrolled to: a page is read from its beginning.
    (this.guard.lent ? this.dialog : (first ?? key ?? close ?? this.dialog)).focus({ preventScroll: true });
    return new Promise((resolve) => void (this.#open = { form, resolve, says: !submit, closes: isBare ? "Escape" : closes, typed }));
  }

  /** Ends the open form: whoever waits is told how, and what was typed is in no field any more, shown or not. */
  end(state: Filled["state"] = "closed", shut = true): void {
    // Whatever it covered is bare, or it is another's place now.
    this.guard.arm();
    this.#open?.resolve({ state });
    this.#open = undefined;
    [this.#stays, this.#dressed] = [undefined, undefined];
    this.dialog.removeAttribute("aria-busy");
    for (const field of this.dialog.querySelectorAll<HTMLInputElement | HTMLTextAreaElement>("input, textarea")) field.value = "";
    if (shut && this.#leaves && this.dialog.open) {
      this.#left = true;
      for (const it of this.#controls()) it.disabled = true;
      return this.#leaves();
    }
    this.dialog.replaceChildren();
    if (shut && this.dialog.open) this.dialog.close();
  }

  /** The host has what stands there go. */
  goes(): void {
    this.end("done", false);
    this.#left = false;
    if (this.dialog.open) this.dialog.close();
  }
}
