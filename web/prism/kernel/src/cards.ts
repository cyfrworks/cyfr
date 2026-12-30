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
}

/** Where the focus is: in the page, in a frame of the page's own, or with neither. */
export type Focus = "page" | "framed" | "away";
/** How often a guard looks where the focus is: often enough that it never runs out while the focus is away. */
const LOOK_MS = GUARD_MS / 4;

/** One press of one key or one pointer, from its going down to its coming up. */
interface Press {
  on: EventTarget | null;
  /** It went down on what was armed. */
  armed: boolean;
  /** No key that repeats made it, and nothing came, went or moved since it went down. */
  fresh: boolean;
  /** It came up where it went down: the click a browser makes of that is its. */
  up: boolean;
  /** Enter went down, or is down still: the click a browser makes of that at once is its. */
  due: boolean;
  /** What Enter presses as it comes up. */
  presses?: HTMLElement;
}

/**
 * What holds every answer, in a card, a form, the bar and the kernel's own
 * page alike. A control is pressed by one key or one pointer that went down
 * on it once it was armed and came up on it, with nothing coming, going or
 * moving between: each key and each pointer is kept apart from the others,
 * a key that repeats presses nothing, and Enter presses as it comes up. A
 * click that no key and no pointer made, as what reads the page to its
 * person makes one, is a press whole, and waits for the guard alone.
 */
export class Guard {
  #until = 0;
  /** Every key and pointer that is down, or came up and is yet to click, by which it is. */
  readonly #presses = new Map<string, Press>();
  /** The pointer that went down last, for a browser whose click does not say which made it. */
  #pointer = "";
  /** What Enter presses now, as it comes up: the one click that is taken whole. */
  #pressing: HTMLElement | undefined;
  /** The focus is in a frame of this page, which is no leaving of it. */
  #framed = false;
  readonly #now: () => number;

  constructor(now: () => number) {
    this.#now = now;
  }

  /** Something came, went, moved or was come back to: no press that is on its way counts, and whatever is pressed waits anew. */
  arm(): void {
    this.#until = this.#now() + GUARD_MS;
    for (const press of this.#presses.values()) press.fresh = false;
  }

  get holds(): boolean {
    return this.#now() < this.#until;
  }

  /**
   * Hears of `page` what its person presses, and what changes beneath them:
   * its size, whether it is seen, and whether it has the focus. `focus`
   * says where that is. In a frame of the page's own it has not left: a
   * click back into the page comes from there. A frame that has it hears
   * alone of its going elsewhere, so the guard looks, and for as long as the
   * focus is away nothing is armed.
   */
  watch(page: Watched, focus: () => Focus): void {
    /** Which key or pointer an event is of, of those that press: the left and middle buttons, Enter and Space. */
    const which = (event: Event): string | undefined => {
      const { pointerId, button, key } = event as PointerEvent & KeyboardEvent;
      if (pointerId !== undefined) return button > 1 ? undefined : `pointer ${pointerId}`;
      return key === "Enter" || key === " " ? key : undefined;
    };
    const down = (event: Event) => {
      const id = which(event);
      if (id === undefined) return;
      const held = this.#presses.get(id);
      const { repeat } = event as KeyboardEvent;
      // A key that repeats is the press it was, or one that began before anything here could be pressed: it presses nothing either way.
      const press = repeat && held ? held : { on: event.target, armed: !this.holds, fresh: !repeat, up: false, due: false };
      press.fresh &&= !repeat;
      press.due = id === "Enter";
      this.#presses.set(id, press);
      if (event.type === "pointerdown") this.#pointer = id;
    };
    const up = (event: Event) => {
      const id = which(event);
      const press = id === undefined ? undefined : this.#presses.get(id);
      if (id === undefined || !press) return;
      const here = event.type !== "pointercancel" && event.target === press.on;
      // A pointer or Space that comes up where it went down is clicked by its browser next. Anything else is over.
      if (here && id !== "Enter") return void (press.up = true);
      this.#presses.delete(id);
      if (!here || !press.presses || !press.fresh) return;
      this.#pressing = press.presses;
      press.presses.click();
      this.#pressing = undefined;
    };
    for (const begun of ["pointerdown", "keydown"]) page.addEventListener(begun, down, true);
    for (const ended of ["pointerup", "pointercancel", "keyup"]) page.addEventListener(ended, up, true);
    for (const moved of ["resize", "visibilitychange", "pageshow"]) page.addEventListener(moved, () => this.arm());
    page.addEventListener("blur", () => {
      this.#framed = focus() === "framed";
      if (!this.#framed) this.arm();
    });
    page.setInterval(() => void (focus() === "away" && this.arm()), LOOK_MS);
    page.addEventListener("focus", () => {
      if (!this.#framed) this.arm();
      this.#framed = false;
    });
  }

  /**
   * Has `control` do `pressed` when it is pressed, and nothing when it is
   * clicked any other way: a link is not followed then, and a form is not
   * sent. One that is `free` gives nothing to anybody and answers no card:
   * it needs a press whole, and waits for nothing. A press may begin
   * anywhere in `within`: a form's key is pressed in its fields.
   */
  on<Control extends HTMLElement>(control: Control, pressed: (event: Event) => void, free = false, within: Node = control): Control {
    const heard = (event: Event) => {
      // The middle button follows a link as the left one does. No other button presses anything.
      if (event.type === "auxclick" && (event as MouseEvent).button !== 1) return;
      if (this.#counts(event, control, within, free)) pressed(event);
      else event.preventDefault();
    };
    control.addEventListener("click", heard);
    control.addEventListener("auxclick", heard);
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
    const counts = (press: Press) => within.contains(press.on as Node | null) && press.fresh && (free || press.armed);
    // A pointer's click says which pointer, or that it is one's: it is that press, as it went down.
    const pointer = pointerId === undefined ? (detail > 0 ? this.#pointer : "") : pointerId < 0 ? "" : `pointer ${pointerId}`;
    const pressed = this.#presses.get(pointer);
    if (pressed) {
      this.#presses.delete(pointer);
      return counts(pressed);
    }
    if (pointer === "") {
      // Space clicks what it came up on, and Enter what it went down on, which it presses only as it comes up.
      const space = this.#presses.get(" ");
      if (space?.up && within.contains(space.on as Node | null)) {
        this.#presses.delete(" ");
        return counts(space);
      }
      const enter = this.#presses.get("Enter");
      if (enter?.due && within.contains(enter.on as Node | null)) {
        enter.due = false;
        if (counts(enter)) enter.presses = control;
        return false;
      }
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
  const { card, revision, kind, state, title, sentence, facts, verdicts: offered, signing, line, payload } = value;
  const known = typeof kind === "string" && Object.hasOwn(kinds, kind);
  const may: readonly unknown[] = known ? kinds[kind as Kind] : [];
  const whole =
    known &&
    isCardId(card) &&
    Number.isSafeInteger(revision) &&
    ["open", "left", "settled", "expired", "withdrawn"].includes(state as string) &&
    said(title) &&
    [sentence, line, payload].every((text) => text === undefined || typeof text === "string") &&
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
