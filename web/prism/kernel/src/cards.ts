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

/** The one press there is: what went down first while nothing else was down, and where. */
interface Press {
  /** Which key or pointer went down. */
  by: string;
  on: EventTarget | null;
  /** It went down on what was armed. */
  armed: boolean;
  /** Nothing else went down, repeated, came, went or moved since. */
  whole: boolean;
  /** What Enter presses as it comes up. */
  presses?: HTMLElement;
}

/** A pointer or Space that came up where it went down, whose click a browser makes next. */
interface Up {
  by: string;
  on: EventTarget | null;
  armed: boolean;
  whole: boolean;
  at: number;
}

/**
 * What holds every answer, in a card, a form, the bar and the kernel's own
 * page alike. There is one press at a time: one key or one pointer that
 * goes down on a control once it is armed and comes up on it. Anything else
 * that goes down, repeats, comes, goes or moves in between ends it, and
 * what comes up then presses nothing. Enter presses as it comes up. A click
 * that no key and no pointer made, as what reads the page to its person
 * makes one, is a press whole, and waits for the guard alone.
 */
export class Guard {
  #until = 0;
  /** Every key and pointer that is down. */
  readonly #down = new Set<string>();
  /** Those that were down as the page last lost the focus: where they come up is not heard here, and if it is, they press nothing. */
  #lost = new Set<string>();
  #press: Press | undefined;
  #up: Up | undefined;
  /** Enter went down, or is down still: the click a browser makes of that at once is its, and no press yet. */
  #due = false;
  /** The pointer that went down last, for a browser whose click does not say which made it. */
  #pointer = "";
  /** What Enter presses now, as it comes up: the one click that is taken whole. */
  #pressing: HTMLElement | undefined;
  /** The window did not have the focus when the guard last looked. */
  #away = false;
  /** The page lost the focus, and whether its window did is yet to be seen. */
  #leaving = false;
  readonly #now: () => number;

  constructor(now: () => number) {
    this.#now = now;
  }

  /** Something came, went, moved or was come back to: no press that is on its way counts, and whatever is pressed waits anew. */
  arm(): void {
    this.#until = this.#now() + GUARD_MS;
    if (this.#press) this.#press.whole = false;
    if (this.#up) this.#up.whole = false;
  }

  get holds(): boolean {
    return this.#now() < this.#until;
  }

  /**
   * Hears of `page` what its person presses, and what changes beneath them:
   * its size, whether it is seen, and whether its window has the focus,
   * which `away` says it has not. The page's own frame having the focus is
   * the window having it: a click back into the page comes from there. The
   * page hears of its losing the focus and looks at once where that went,
   * and it looks again and again besides, since a frame that has the focus
   * hears alone of its going to another window. While the window is without
   * the focus nothing is armed, and all waits anew as it comes back.
   */
  watch(page: Watched, away: () => boolean): void {
    /** Which key or pointer an event is of, of those that press: the left and middle buttons, each Enter key, and Space on a button. */
    const which = (event: Event): string | undefined => {
      const { pointerId, button, code, key, target } = event as PointerEvent & KeyboardEvent;
      if (pointerId !== undefined) return button > 1 ? undefined : `pointer ${pointerId}`;
      if (key === "Enter") return code || key;
      // Space typed into a field is a letter of what is typed there.
      return key === " " && (target as Element | null)?.tagName?.toLowerCase() === "button" ? "Space" : undefined;
    };
    const enters = (by: string) => by.endsWith("Enter");
    const down = (event: Event) => {
      const by = which(event);
      if (by === undefined) return;
      if (event.type === "pointerdown") this.#pointer = by;
      const { repeat } = event as KeyboardEvent;
      const went = this.#down.has(by);
      this.#down.add(by);
      this.#lost.delete(by);
      this.#up = undefined;
      this.#due = enters(by);
      if (this.#press?.by === by && repeat) {
        this.#press.whole = false;
      } else if (!this.#press || went) {
        // Nothing else is down, or this one's coming up was never heard: a press begins. A key that repeats began it before anything here could be pressed.
        this.#down.clear();
        this.#down.add(by);
        this.#press = { by, on: event.target, armed: !this.holds, whole: !repeat };
      } else {
        // Something else went down in between.
        this.#press.whole = false;
      }
    };
    const up = (event: Event) => {
      const by = which(event);
      if (by === undefined) return;
      const clicks = !enters(by) && event.type !== "pointercancel";
      if (enters(by)) this.#due = false;
      if (this.#lost.delete(by)) {
        // Held while the page was without the focus: it presses nothing where it comes up.
        if (clicks) this.#up = { by, on: event.target, armed: false, whole: false, at: this.#now() };
        return;
      }
      if (!this.#down.delete(by)) return;
      const press = this.#press;
      const alone = this.#down.size === 0;
      if (alone) this.#press = undefined;
      else if (press) press.whole = false;
      const whole = press !== undefined && press.by === by && alone && press.whole && event.type !== "pointercancel" && event.target === press.on;
      // A browser clicks what a pointer or Space comes up on, where it went down there: whether that is a press is known by then.
      if (clicks) return void (this.#up = { by, on: event.target, armed: press?.armed === true, whole, at: this.#now() });
      if (!whole || !press?.presses) return;
      this.#pressing = press.presses;
      press.presses.click();
      this.#pressing = undefined;
    };
    for (const begun of ["pointerdown", "keydown"]) page.addEventListener(begun, down, true);
    for (const ended of ["pointerup", "pointercancel", "keyup"]) page.addEventListener(ended, up, true);
    for (const moved of ["resize", "visibilitychange", "pageshow"]) page.addEventListener(moved, () => this.arm());
    /** Looks whether the window has the focus. */
    const look = () => {
      const was = this.#away;
      this.#away = away();
      this.#leaving = false;
      if (was || this.#away) this.arm();
    };
    // An element's losing or getting the focus is told on its way down from the window too: only the window's own is meant.
    const own = (event: Event) => event.target === (page as unknown);
    page.addEventListener("blur", (event) => {
      if (!own(event)) return;
      // Whatever is down comes up where the focus went, the page's own frame or another window.
      this.#lost = new Set(this.#down);
      this.#down.clear();
      this.#press = undefined;
      this.#due = false;
      // Where it went is not known in every browser yet.
      this.#leaving = true;
      page.setTimeout(look, 0);
    });
    page.addEventListener("focus", (event) => {
      // Back before it was seen where the focus had gone: nobody works in the frame for so short a while, so it was another window.
      if (!own(event)) return;
      if (this.#leaving || this.#away) this.arm();
      this.#away = this.#leaving = false;
    });
    page.setInterval(look, LOOK_MS);
  }

  /**
   * Has `control` do `pressed` when it is pressed, and nothing when it is
   * clicked any other way: a link is not followed then, and a form is not
   * sent. One that is `free` gives nothing to anybody and answers no card:
   * it needs a press whole, and waits for nothing. A press may begin
   * anywhere in `within`: a form's key is pressed in its fields. A link is
   * followed by the middle button as by the left, and nothing else is
   * pressed by it.
   */
  on<Control extends HTMLElement>(control: Control, pressed: (event: Event) => void, free = false, within: Node = control): Control {
    const heard = (event: Event) => {
      if (event.type === "auxclick" && (event as MouseEvent).button !== 1) return;
      if (this.#counts(event, control, within, free)) pressed(event);
      else event.preventDefault();
    };
    control.addEventListener("click", heard);
    if (control.tagName.toLowerCase() === "a") control.addEventListener("auxclick", heard);
    return control;
  }

  /** A button that does `pressed`, and is no form's to send unless it says so. */
  button(label: string, pressed: (event: Event) => void, attributes: Record<string, string> = {}, free = false): HTMLButtonElement {
    return this.on(el("button", { type: "button", ...attributes }, label), pressed, free);
  }

  /** Whether the click that is heard now on `control`, of a press begun `within`, presses it. */
  #counts(event: Event, control: HTMLElement, within: Node, free: boolean): boolean {
    if (this.#pressing === control) return true;
    const { pointerId, detail } = event as PointerEvent;
    const counts = (press: { on: EventTarget | null; armed: boolean; whole: boolean }) => within.contains(press.on as Node | null) && press.whole && (free || press.armed);
    // What came up is clicked at once: a click long after is none of its.
    const up = this.#up && this.#now() - this.#up.at < GUARD_MS ? this.#up : undefined;
    const press = this.#press;
    // A pointer's click says which pointer, or that it is one's.
    const pointer = pointerId === undefined ? (detail > 0 ? this.#pointer : "") : pointerId < 0 ? "" : `pointer ${pointerId}`;
    if (pointer !== "") {
      if (this.#lost.has(pointer)) return false;
      if (up?.by === pointer) {
        this.#up = undefined;
        return counts(up);
      }
      if (this.#down.has(pointer)) {
        // Clicked before it came up, as a button is while another is held: it is that press, once.
        const whole = press !== undefined && press.by === pointer && this.#down.size === 1 && counts(press);
        if (press) press.whole = false;
        return whole;
      }
    } else if (up?.by === "Space" && within.contains(up.on as Node | null)) {
      this.#up = undefined;
      return counts(up);
    } else if (this.#due) {
      // Enter clicks as it goes down, and presses only as it comes up: what it clicked is remembered where Enter is the press.
      this.#due = false;
      if (press && this.#down.size === 1 && counts(press)) press.presses = control;
      return false;
    }
    // No key and no pointer that is known made it: it is a press whole.
    return free || !this.holds;
  }
}

const words: Record<Verdict, string> = { deny: "Deny", cancel: "Cancel", dismiss: "Dismiss", allow_once: "Allow once", allow_always: "Always allow", sign: "Sign" };
const safe = (verdict: Verdict) => verdict === "deny" || verdict === "cancel" || verdict === "dismiss";
const said = (value: unknown) => typeof value === "string" && value !== "";

/** `value` as a card, or nothing when it is none. */
export function readCard(value: unknown): Card | undefined {
  if (!isObject(value)) return undefined;
  const { card, revision, kind, state, title, sentence, facts, verdicts: offered, deadline, signing, line, payload } = value;
  const known = typeof kind === "string" && Object.hasOwn(kinds, kind);
  const may: readonly unknown[] = known ? kinds[kind as Kind] : [];
  const whole =
    known &&
    isCardId(card) &&
    Number.isSafeInteger(revision) &&
    ["open", "left", "settled", "expired", "withdrawn"].includes(state as string) &&
    said(title) &&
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
  /** Whether a card is open, and how many wait, that one among them. Never what one says. */
  state(open: boolean, waiting: number): void;
  guard: Guard;
}

export class SystemLayer {
  readonly dialog = el("dialog", { class: "system", tabindex: "-1", "aria-labelledby": "card-title", "aria-describedby": "card-sentence" });
  readonly #waiting = new Map<string, Card>();
  readonly #answers: Answers;
  #shown: Card | undefined;
  #busy = false;

  constructor(answers: Answers) {
    this.#answers = answers;
    // Only an answer closes a card. A browser closes one all the same when Escape is pressed again, or before
    // anything else was: a card that is still asked is shown again as it closes, its approving answers waiting anew.
    this.dialog.addEventListener("cancel", (event) => event.preventDefault());
    this.dialog.addEventListener("close", () => {
      if (!this.#shown || this.dialog.open) return;
      this.dialog.showModal();
      this.#answers.guard.arm();
      (this.dialog.querySelectorAll("button")[0] ?? this.dialog).focus();
    });
    trapFocus(this.dialog, () => [...this.dialog.querySelectorAll("button")]);
  }

  get open(): boolean {
    return this.#waiting.size > 0;
  }

  /** One item of the stream: a card to show, or the end of one. */
  take(item: unknown): Card | undefined {
    const card = readCard(item);
    if (!card) return;
    // A card nobody was watching (`left`) waits for its answer as an open one does. One with no answer here is not asked.
    if ((card.state === "open" || card.state === "left") && card.verdicts.length > 0) this.#waiting.set(card.card, card);
    else this.#waiting.delete(card.card);
    this.#draw();
    return card;
  }

  /** Puts an open card over what the kernel itself opened since, the one thing that ever stands over a card. Uncovered, its approving answers wait anew. */
  raise(): void {
    if (!this.dialog.open) return;
    this.dialog.close();
    this.dialog.showModal();
    this.#answers.guard.arm();
  }

  /** The session is over: nothing is asked any more. */
  clear(): void {
    this.#waiting.clear();
    this.#draw();
  }

  #draw(): void {
    const [first] = this.#waiting.values();
    this.#answers.state(first !== undefined, this.#waiting.size);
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
    const buttons = offered.map((verdict) => this.#answers.guard.button(words[verdict], () => void this.#answer(first, verdict, status), { class: safe(verdict) ? "safe" : "approve" }));
    const facts = first.facts.flatMap((fact) => [el("dt", {}, fact.label), el("dd", fact.untrusted ? { class: "untrusted" } : {}, fact.value)]);
    this.dialog.setAttribute("class", `system ${first.kind}${first.line === "secret" ? " secret" : ""}`);
    this.dialog.replaceChildren(
      el("h2", { id: "card-title" }, first.title),
      el("p", { id: "card-sentence" }, first.sentence ?? ""),
      el("dl", {}, ...facts),
      ...(first.payload ? [el("pre", { class: "untrusted" }, first.payload)] : []),
      status,
      el("div", { class: "answers" }, ...buttons),
    );
    if (!this.dialog.open) this.dialog.showModal();
    this.#answers.guard.arm();
    (buttons.find((_, at) => safe(offered[at] as Verdict)) ?? this.dialog).focus();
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
