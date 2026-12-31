// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The System Layer: the cards the home asks its person, one at a time, in a
// dialog of the browser's top layer that no frame can draw over. A card is
// shown as the home stored it, in plain text, with the answers it offers
// and no others, and what its person chose goes back to the home.

import { el, trapFocus } from "./dom.ts";
import { isObject } from "./wire/port.ts";
import { isCardId } from "./wire/rejection.ts";
import type { Outcome } from "./sync.ts";

/** The four kinds of card, and what this screen may answer each (`sanctum::cards`). A card offers some of these and no other. */
export const kinds = {
  line: ["deny", "allow_once", "allow_always"],
  ask: ["deny", "allow_once", "allow_always"],
  fresh_confirmation: ["cancel", "sign"],
  restore_checklist: ["dismiss"],
} as const;
export type Kind = keyof typeof kinds;
export type Verdict = (typeof kinds)[Kind][number];

export interface Fact {
  label: string;
  value: string;
  /** Written by an outsider: text that may say anything. */
  untrusted: boolean;
}

/** One item of `system.cards`. A restore's checklist lists what was suspended as its facts. */
export interface Card {
  card: string;
  revision: number;
  kind: Kind;
  state: "open" | "left" | "settled" | "expired" | "withdrawn";
  title: string;
  sentence?: string;
  facts: Fact[];
  verdicts: Verdict[];
  /** Until when it may be answered, in milliseconds since 1970. */
  deadline?: number;
  /** When it was asked, of one that was left for its person: they were not there. */
  asked_at?: number;
  /** What it was answered with, once it was. */
  verdict?: Verdict;
  /** What the account's pages sign, with `sign` among the verdicts. */
  signing?: string;
  /** Which of the lines a line is: one of `secret` asks to disclose one. */
  line?: string;
  /** What exactly would be done, as it would be sent: text of an outsider's. */
  payload?: string;
}

/** Nothing that gives anything to anybody is pressed this soon after it is shown. */
export const GUARD_MS = 400;

/** What a guard watches: the kernel's window, or what stands for one. */
export interface Watched {
  addEventListener(type: string, heard: (event: Event) => void, capture?: boolean): void;
  setInterval(run: () => void, ms: number): unknown;
  setTimeout(run: () => void, ms: number): unknown;
}

/** How often a guard looks whether its window has the focus: often enough that it never runs out while the window does not. */
const LOOK_MS = GUARD_MS / 8;

/** The one press there is: what went down on a control, and what it presses. */
interface Press {
  /** Which key or pointer went down. */
  by: string;
  /** Which button of a pointer: the left is 0 and the middle 1. */
  button?: number;
  on: EventTarget | null;
  /** What it presses: a form's key, for Enter in one of the form's fields. */
  presses: HTMLElement;
  /** It may be pressed: it was armed as this went down, or waits for nothing. */
  armed: boolean;
  /** No key that repeats made it. */
  whole: boolean;
}

/** What a press on a control or anywhere within it does. */
interface Pressed {
  control: HTMLElement;
  waits: Waits;
}

/**
 * What a control waits for before a press of it counts. Whatever says yes,
 * sends or changes something waits for `all`: the guard, and the kernel's
 * line saying who is signed in. What says no or sets something aside waits
 * for the `guard` alone. What closes, looks, or changes only what is typed
 * waits for `nothing`, and needs a press whole.
 */
export type Waits = "all" | "guard" | "nothing";

/**
 * What holds every answer, in a card, a form, the bar and the kernel's own
 * page alike. There is one press at a time: one key or one pointer that
 * goes down on a control once it is armed and comes up on it. A second
 * thing that goes down ends it and begins none, and so does whatever comes,
 * goes or moves in between. The guard keeps nothing of what was ended: a
 * pointer's click that is no press is known by itself, and Enter and Space
 * click nothing, since the guard presses for them as they come up. A click
 * that says no pointer made it is what reads the page to its person, and
 * waits for the guard alone.
 */
export class Guard {
  #until = 0;
  /** The press that is down. */
  #press: Press | undefined;
  /** The pointer's press that came up where it went down, until its browser clicks. */
  #up: Press | undefined;
  /** What a key presses, by the control or by what the control's press may begin in. */
  readonly #pressed = new WeakMap<object, Pressed>();
  /** What a key presses now, as it comes up: the one click that is taken whole. */
  #pressing: HTMLElement | undefined;
  /** Whether the kernel's line says who is signed in. */
  #sure = false;
  /** Where Enter is down for something of the field's own, as it takes a word of a way of writing or opens a list to choose from: what a browser makes of that key there is no press. */
  #writing: EventTarget | null | undefined;
  /** The window did not have the focus when the guard last looked. */
  #away = false;
  /** Hears whenever something begins to be held back, or the line comes to say who is signed in. That the guard's time is over is told to nobody. */
  shows: () => void = () => {};
  readonly #now: () => number;

  constructor(now: () => number) {
    this.#now = now;
  }

  /** Something came, went, moved or was come back to: the press that is on its way is over, and whatever is pressed waits anew. */
  arm(): void {
    this.#until = this.#now() + GUARD_MS;
    this.#press = this.#up = undefined;
    this.shows();
  }

  /** The line says who is signed in, or says it no more. All waits anew as it comes to say it: what was read before is not what is pressed for. */
  sure(is: boolean): void {
    if (is) this.arm();
    this.#sure = is;
    this.shows();
  }

  get holds(): boolean {
    return this.#now() < this.#until;
  }

  /** What is held back now, by what it waits for: a press of it does nothing yet. */
  get held(): Waits[] {
    return this.holds ? ["guard", "all"] : this.#sure ? [] : ["all"];
  }

  /**
   * Hears of `page` what its person presses, and what changes beneath them:
   * its size, whether it is seen, and whether its window has the focus,
   * which `away` says it has not. The page's own frame having the focus is
   * the window having it: a click back into the page comes from there. The
   * page looks as it loses the focus and as it gets it back, and again and
   * again besides, since a frame that has the focus hears alone of its going
   * to another window. All waits anew where the window was seen without the
   * focus, and nowhere else.
   */
  watch(page: Watched, away: () => boolean): void {
    /** What a key that went down on `target` presses: Enter a control or a form's field, Space a button. */
    const keyed = (key: string, target: EventTarget | null): Pressed | undefined => {
      const tag = (target as Element | null)?.tagName?.toLowerCase();
      if (key === " " ? tag !== "button" : key !== "Enter" || !["button", "a", "input"].includes(tag ?? "")) return undefined;
      for (let at = target as Node | null; at; at = at.parentNode) if (this.#pressed.has(at)) return this.#pressed.get(at);
      return undefined;
    };
    /** Whether what is kept of Enter is kept for a list to choose from. */
    const listed = () => (this.#writing as Element | null | undefined)?.tagName?.toLowerCase() === "select";
    /** Begins the press of `by` on `presses`, or ends the one there is: a second thing that goes down is none itself. */
    const begins = (by: string, on: EventTarget | null, { control, waits }: Pressed, button?: number) => {
      this.#up = undefined;
      this.#press = this.#press ? undefined : { by, on, presses: control, armed: waits === "nothing" || !this.holds, whole: true, ...(button === undefined ? {} : { button }) };
    };
    page.addEventListener("keydown", (event) => {
      const { key, code, repeat, target, isComposing, keyCode, metaKey } = event as KeyboardEvent;
      // A key that belongs to a way of writing, as Enter that takes a word of it, is that way's own, and no press. Some browsers send the form it is in all the same: that is held back until the key is up.
      if (isComposing || keyCode === 229) return void ((code || key).endsWith("Enter") && (this.#writing = target));
      // Enter on a list to choose from is that list's, to open it or to choose in it. A browser that sends the form with it presses nothing.
      this.#writing = key === "Enter" ? target : undefined;
      if (!listed()) this.#writing = undefined;
      const by = code || key;
      const pressed = keyed(key, target);
      // The key is the guard's to press with: its browser clicks nothing for it.
      if (pressed) event.preventDefault();
      // A key that goes down with the command key held may never be told to come up: it is a second thing, and no press.
      if (metaKey) this.#press = this.#up = undefined;
      else if (repeat) {
        // A key that is held presses nothing, and one that was down before anything here could be pressed never began.
        if (this.#press?.by === by) this.#press.whole = false;
      } else if (pressed) begins(by, target, pressed);
      // Any other key that goes down is a second thing: Tab that takes the focus elsewhere and back, as much as a letter.
      else this.#press = this.#up = undefined;
    }, true);
    page.addEventListener("keyup", (event) => {
      const { key, code, target } = event as KeyboardEvent;
      const press = this.#press;
      // Enter that opened a list comes up in that list, and not here: whatever key comes up next says that the list is done with.
      if ((code || key).endsWith("Enter") || listed()) this.#writing = undefined;
      if (keyed(key, target)) event.preventDefault();
      // What comes up is let go wherever it comes up, and presses only where it went down.
      if (press?.by !== (code || key)) return;
      this.#press = undefined;
      if (target !== press.on || !press.whole || !press.armed) return;
      this.#pressing = press.presses;
      press.presses.click();
      this.#pressing = undefined;
    }, true);
    page.addEventListener("pointerdown", (event) => {
      const { pointerId, button, target } = event as PointerEvent;
      if (listed()) this.#writing = undefined;
      begins(`pointer ${pointerId}`, target, { control: target as HTMLElement, waits: "all" }, button);
    }, true);
    // A mouse tells of its second button by no pointer of its own: it ends the press as any second thing does.
    page.addEventListener("mousedown", (event) => {
      if ((event as MouseEvent).button !== (this.#press ?? this.#up)?.button) this.#press = this.#up = undefined;
    }, true);
    const lifts = (event: Event) => {
      const press = this.#press;
      if (press?.by !== `pointer ${(event as PointerEvent).pointerId}`) return;
      this.#press = undefined;
      // It came up where it went down, by the button that went down, and was not taken away.
      if (event.type === "pointerup" && event.target === press.on && (event as PointerEvent).button === press.button) this.#up = press;
    };
    for (const lifted of ["pointerup", "pointercancel"]) page.addEventListener(lifted, lifts, true);
    for (const moved of ["resize", "visibilitychange", "pageshow"]) page.addEventListener(moved, () => this.arm());
    /** Looks whether the window has the focus. */
    const look = () => {
      const was = this.#away;
      this.#away = away();
      if (was || this.#away) this.arm();
    };
    page.addEventListener("blur", () => {
      // A key comes up where the focus went, so its press is over, and so is what is kept of Enter that took a word. A pointer comes up where it went down, whoever has the focus: a script that takes the focus for the page's own frame keeps nobody from pressing.
      if (this.#press?.button === undefined) this.#press = undefined;
      this.#writing = undefined;
      look();
      // Where the focus went is known a moment later in every browser.
      page.setTimeout(look, 0);
    });
    page.addEventListener("focus", look);
    page.setInterval(look, LOOK_MS);
  }

  /**
   * Has `control` do `pressed` when it is pressed, and nothing when it is
   * clicked any other way: a link is not followed then, and a form is not
   * sent. What it waits for is said by `waits`, and is everything where
   * nothing is said: whatever says yes, sends or changes something is
   * pressed only once it has stood for the guard and the kernel's line says
   * who is signed in. Enter presses it from
   * anywhere in `within`: a form's key is pressed in its fields. A link is
   * followed by the middle button as by the left, and nothing else is
   * pressed by it.
   */
  on<Control extends HTMLElement>(control: Control, pressed: (event: Event) => void, waits: Waits = "all", within: Node = control): Control {
    const heard = (event: Event) => {
      if (event.type === "auxclick" && (event as MouseEvent).button !== 1) return;
      if (this.#counts(event, control, waits, within)) pressed(event);
      else event.preventDefault();
    };
    this.#pressed.set(within, { control, waits });
    control.setAttribute("data-waits", waits);
    control.addEventListener("click", heard);
    if (control.tagName.toLowerCase() === "a") control.addEventListener("auxclick", heard);
    return control;
  }

  /** A button that does `pressed`, and is no form's to send unless it says so. */
  button(label: string, pressed: (event: Event) => void, attributes: Record<string, string> = {}, waits: Waits = "all"): HTMLButtonElement {
    return this.on(el("button", { type: "button", ...attributes }, label), pressed, waits);
  }

  /** Whether the click that is heard now on `control`, whose press may begin `within`, presses it. */
  #counts(event: Event, control: HTMLElement, waits: Waits, within: Node): boolean {
    if (waits === "all" && !this.#sure) return false;
    const free = waits === "nothing";
    if (this.#pressing === control) return true;
    // A click says whether a pointer made it. One that no pointer made, and no key can make here, is a press whole: but for the one a browser makes of Enter that is a field's own, as it takes a word there or opens a list.
    if (!((event as MouseEvent).detail > 0)) return !(this.#writing && within.contains(this.#writing as Node)) && (free || !this.holds);
    // A pointer's click is the press of the pointer that went down on this control and came up on it, by the button that clicks. Not every browser says which pointer clicked, so the one that came up last is it.
    const press = this.#up;
    this.#press = this.#up = undefined;
    return press !== undefined && press.button === (event.type === "auxclick" ? 1 : 0) && control.contains(press.on as Node | null) && (free || press.armed);
  }
}

const words: Record<Verdict, string> = { deny: "Deny", cancel: "Cancel", dismiss: "Dismiss", allow_once: "Allow once", allow_always: "Always allow", sign: "Sign" };
const safe = (verdict: Verdict) => verdict === "deny" || verdict === "cancel" || verdict === "dismiss";
const said = (value: unknown) => typeof value === "string" && value !== "";

/** Under how much time what is left is said in seconds, which count down. */
const SHORT_MS = 2 * 60_000;
/** How long something may still be answered that runs out at `deadline`, by this browser's clock: to the second that has begun, and nothing once that is over. What came of it then is the home's to say, however long that takes. */
export function lasts(deadline: number): string | undefined {
  const left = deadline - Date.now();
  if (left >= SHORT_MS) {
    const [day, at] = [new Date(deadline), new Date(deadline).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })];
    return `until ${day.toDateString() === new Date().toDateString() ? "" : `${day.toLocaleDateString("en-GB", { day: "numeric", month: "short" })}, `}${at}`;
  }
  const seconds = Math.ceil(left / 1_000);
  return seconds > 0 ? `for ${seconds} more second${seconds === 1 ? "" : "s"}` : undefined;
}
/** The longest that `lasts` says of each kind. What it stands in keeps room for them, so that nothing moves as one takes the place of another. */
export const LONGEST = [`for ${SHORT_MS / 1_000} more seconds`, "until 30 Sept, 00:00"] as const;
/** What a card says once its time is over: the longest of all it says of its time. */
const OVER = "Its time is over. Waiting for this CYFR to say what came of it.";

/** What is said of a card that is asked in the place of one that was signed. */
const CHANGED = "Nothing was done: something changed since you signed, or too long passed. This shows how it stands now.";

/** `value` as a card, or nothing when it is none. */
export function readCard(value: unknown): Card | undefined {
  if (!isObject(value)) return undefined;
  const { card, revision, kind, state, title, sentence, facts, verdicts: offered, deadline, signing, line, payload, asked_at } = value;
  const known = typeof kind === "string" && Object.hasOwn(kinds, kind);
  const may: readonly unknown[] = known ? kinds[kind as Kind] : [];
  const whole =
    known &&
    isCardId(card) &&
    Number.isSafeInteger(revision) &&
    ["open", "left", "settled", "expired", "withdrawn"].includes(state as string) &&
    said(title) &&
    (asked_at === undefined || (Number.isSafeInteger(asked_at) && (asked_at as number) >= 0)) &&
    [sentence, line, payload].every((text) => text === undefined || typeof text === "string") &&
    (deadline === undefined || Number.isSafeInteger(deadline)) &&
    Array.isArray(offered) &&
    offered.every((verdict) => may.includes(verdict)) &&
    // A card to sign that names nothing to sign is none. Neither is an ask that does not show what would be done.
    (offered.includes("sign") ? said(signing) : signing === undefined) &&
    // One that no longer waits needs none of it to be taken down.
    (kind !== "ask" || said(payload) || (state !== "open" && state !== "left")) &&
    Array.isArray(facts) &&
    facts.every((fact) => isObject(fact) && typeof fact.label === "string" && typeof fact.value === "string" && typeof fact.untrusted === "boolean");
  return whole ? (value as unknown as Card) : undefined;
}

export interface Answers {
  /** Sends the person's answer to the home. */
  settle(card: Card, verdict: Verdict): Promise<Outcome>;
  /** Takes the person to sign `card` with their account's key, or says why it cannot be signed here. */
  sign(card: Card): string | undefined;
  /** Whether `card` is asked in the place of one its person signed. */
  isAgain(card: Card): boolean;
  /** Whether a card is open, and how many wait, that one among them. Never what one says. */
  state(open: boolean, waiting: number): void;
  guard: Guard;
  /** A card is shown, now: who is signed in is read anew for it. */
  shown(): void;
  /** Whether a call of this tab's own waits for `card`: such a card is not set aside. */
  own(card: Card): boolean;
  /** How many cards its person set aside, and the soonest any of them runs out, where one does. */
  later(count: number, until: number | undefined): void;
}

export class SystemLayer {
  readonly dialog = el("dialog", { class: "system", tabindex: "-1", "aria-labelledby": "card-title", "aria-describedby": "card-whose card-sentence" });
  /** What the kernel says of itself while a card is asked: not the card's words, and none of an answer's. */
  readonly notice = el("div", { class: "notice", role: "status", hidden: "" });
  /** Which CYFR asks, and of which account: the kernel's own line, above whatever a card says. */
  readonly whose = el("div", { class: "whose", id: "card-whose", role: "status" });
  readonly #waiting = new Map<string, Card>();
  readonly #answers: Answers;
  #shown: Card | undefined;
  /** The cards its person set aside, for as long as this page lives: each waits, and none is shown until they are taken up again. */
  readonly #aside = new Set<string>();
  /** How long the shown card may still be answered, where it runs out. A browser that translates the page leaves it as it is: it would write over each second, and this over that again, and the answers would move with every one. */
  readonly #time = el("span");
  /** What the shown card is made of, its safe answer the first of its buttons. */
  #made: HTMLElement[] = [];
  /** How far down the shown card its reader is. */
  #at = 0;
  /** How often the card was shown this moment: what scrolls it now is its browser, on the way to what has the focus. */
  #settling = 0;
  #busy = false;

  constructor(answers: Answers) {
    this.#answers = answers;
    this.dialog.addEventListener("scroll", () => {
      if (this.dialog.open && !this.#settling) this.#at = this.dialog.scrollTop;
    });
    // Only an answer closes a card. A browser closes one all the same when Escape is pressed again, or before
    // anything else was: a card that is still asked is shown again as it closes, its approving answers waiting anew.
    this.dialog.addEventListener("cancel", (event) => event.preventDefault());
    this.dialog.addEventListener("close", () => {
      if (this.#shown && !this.dialog.open) this.#show(this.#at);
    });
    trapFocus(this.dialog, () => [...this.dialog.querySelectorAll("button")]);
  }

  /** Whether a card is asked now: one that waits and was not set aside. */
  get open(): boolean {
    return this.#first() !== undefined;
  }

  /** The card that is asked: the first that waits and was not set aside. */
  #first(): Card | undefined {
    for (const card of this.#waiting.values()) if (!this.#aside.has(card.card)) return card;
    return undefined;
  }

  /** How many cards wait, those that were set aside among them. */
  get waiting(): number {
    return this.#waiting.size;
  }

  /** Takes up again every card that was set aside, the first of them first. */
  resume(): void {
    this.#aside.clear();
    this.#draw();
  }

  /** One item of the stream: a card to show, or the end of one. */
  take(item: unknown): Card | undefined {
    const card = readCard(item);
    if (!card) return;
    // A card nobody was watching (`left`) waits for its answer as an open one does. One with no answer here is not asked.
    if ((card.state === "open" || card.state === "left") && card.verdicts.length > 0) this.#waiting.set(card.card, card);
    else {
      this.#waiting.delete(card.card);
      // A card that is over is set aside no more.
      this.#aside.delete(card.card);
    }
    this.#draw();
    return card;
  }

  /** Puts an open card over what the kernel itself opened since, the one thing that ever stands over a card. Uncovered, its approving answers wait anew. */
  raise(): void {
    if (!this.dialog.open) return;
    const at = this.dialog.scrollTop;
    this.dialog.close();
    this.#show(at);
  }

  /** Shows the card `at` that far down, its approving answers waiting anew and its safe answer under the focus. A browser scrolls a dialog it opens to what has the focus there, at once or a moment after, whatever it is asked: so the dialog is opened empty, the card is put in it then, and it is put where it belongs again once its browser has done that, before it is drawn. */
  #show(at: number): void {
    if (!this.dialog.open) {
      this.dialog.replaceChildren();
      this.dialog.showModal();
    }
    this.dialog.replaceChildren(...this.#made);
    this.#answers.shown();
    this.#answers.guard.arm();
    // A card with no safe answer has none of its approving ones under the focus: the dialog has it.
    ([...this.dialog.querySelectorAll("button")].find((made) => made.getAttribute("class") === "safe") ?? this.dialog).focus({ preventScroll: true });
    const put = () => void (this.dialog.scrollTop = this.#at);
    this.#at = at;
    this.#settling++;
    put();
    setTimeout(put, 0);
    requestAnimationFrame(() => {
      put();
      this.#settling--;
    });
  }

  /** A call of this tab's own came to wait for `card`, the first for it or in the place of one that was signed. The card is set aside no more, and where it is shown already it is drawn as what it is now, its approving answers waiting anew. */
  anew(card: string): void {
    const wasAside = this.#aside.delete(card);
    if (this.#shown?.card === card) this.#shown = undefined;
    else if (!wasAside) return;
    this.#draw();
  }

  /** Nothing is asked any more: the cards are read anew from their start, where the session goes on. What was set aside stays so for the card that is told again; with the session `over`, that is forgotten too. */
  clear(over = false): void {
    this.#waiting.clear();
    if (over) this.#aside.clear();
    this.#draw();
  }

  /** Says how long the card that is asked, and the first that runs out of those that were set aside, may still be answered. It is said again as time passes. */
  passes(): void {
    const deadline = this.#first()?.deadline;
    const left = deadline === undefined ? undefined : lasts(deadline);
    const says = left === undefined ? OVER : `This can be answered ${left}.`;
    if (this.#time.textContent !== says) this.#time.textContent = says;
    // What was set aside is counted while it is known to wait: over a gap in the stream it is kept, and counted again as its card is told again.
    const aside = [...this.#aside].flatMap((card) => this.#waiting.get(card) ?? []);
    const until = aside.flatMap(({ deadline }) => deadline ?? []);
    this.#answers.later(aside.length, until.length > 0 ? Math.min(...until) : undefined);
  }

  #draw(): void {
    const first = this.#first();
    this.#answers.state(first !== undefined, this.#waiting.size);
    this.passes();
    if (!first) {
      this.#shown = undefined;
      if (this.dialog.open) this.dialog.close();
      return;
    }
    if (this.#shown?.card === first.card && this.#shown.revision === first.revision) return;
    this.#shown = first;
    this.#busy = false;

    const status = el("p", { class: "status", role: "status" });
    const offered = [...first.verdicts].sort((a, b) => Number(safe(b)) - Number(safe(a)));
    // Setting it aside answers nothing and stops no deadline: the card waits, out of the way, until it is taken up again or this page is loaded anew. It is said as a no is: once the card has stood, whoever is signed in. A card whose call waits in this very tab has none: its person has just asked for it here, and Cancel takes them back to what they asked it from.
    const later = this.#answers.own(first)
      ? []
      : [
          this.#answers.guard.button("Later", () => {
            if (this.#busy || this.#shown !== first) return;
            this.#aside.add(first.card);
            this.#draw();
          }, { class: "safe" }, "guard"),
        ];
    // What approves waits until its person can see who is signed in. What says no does not.
    const buttons = offered.map((verdict) => this.#answers.guard.button(words[verdict], () => void this.#answer(first, verdict, status), { class: safe(verdict) ? "safe" : "approve" }, safe(verdict) ? "guard" : "all"));
    const facts = first.facts.flatMap((fact) => [el("dt", {}, fact.label), el("dd", fact.untrusted ? { class: "untrusted" } : {}, fact.value)]);
    if (first.asked_at !== undefined) facts.push(el("dt", {}, "Asked at"), el("dd", {}, new Date(first.asked_at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })));
    this.dialog.setAttribute("class", `system ${first.kind}${first.line === "secret" ? " secret" : ""}`);
    this.#made = [
      this.whose,
      el("h2", { id: "card-title" }, first.title),
      el("p", { id: "card-sentence" }, first.sentence ?? ""),
      ...(this.#answers.isAgain(first) ? [el("p", { class: "changed", role: "status" }, CHANGED)] : []),
      el("dl", {}, ...facts),
      ...(first.payload ? [el("pre", { class: "untrusted" }, first.payload)] : []),
      status,
      ...(first.deadline === undefined ? [] : [el("p", { class: "time", translate: "no", "data-room": OVER }, this.#time)]),
      el("div", { class: "answers" }, ...buttons, ...later),
      this.notice,
    ];
    // A card longer than its window is read from its beginning.
    this.#show(0);
  }

  async #answer(card: Card, verdict: Verdict, status: HTMLElement): Promise<void> {
    if (this.#busy) return;
    if (verdict === "sign") {
      // Leaving to sign holds the card to nothing: left, kept by the browser or stopped as it loads, it is answered again, its guard begun anew.
      this.#answers.guard.arm();
      return void (status.textContent = this.#answers.sign(card) ?? "");
    }
    this.#busy = true;
    const outcome = await this.#answers.settle(card, verdict);
    if (this.#shown !== card) return;
    this.#busy = false;
    if ("refusal" in outcome) return void (status.textContent = outcome.refusal.message);
    if (this.#waiting.get(card.card) === card) this.#waiting.delete(card.card);
    this.#draw();
  }
}
