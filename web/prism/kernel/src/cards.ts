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

export const verdicts = ["deny", "allow_once", "allow_always", "cancel", "sign", "approve", "dismiss"] as const;
export type Verdict = (typeof verdicts)[number];

/** The five kinds of card, and what this screen may answer each (`sanctum::cards`). A card offers some of these and no other. */
export const kinds = {
  line: ["deny", "allow_once", "allow_always"],
  ask: ["deny", "allow_once", "allow_always"],
  frame_request: ["deny", "approve"],
  fresh_confirmation: ["cancel", "sign"],
  restore_checklist: ["dismiss"],
} as const satisfies Record<string, readonly Verdict[]>;
export type Kind = keyof typeof kinds;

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
  /** The tincture whose app asks: on every frame request, and on a confirmation one raised. */
  app?: string;
  /** The operation a frame request asks for. */
  operation?: string;
  /** What exactly would be done, as it would be sent: text of an outsider's. */
  payload?: string;
}

/** An approving answer takes no click this soon after its card is shown. */
export const GUARD_MS = 400;
/** What holds every such answer, in a card, a form and the bar alike: a click on its way to what stood there before is none of theirs. */
export class Guard {
  #until = 0;
  readonly #now: () => number;

  constructor(now: () => number) {
    this.#now = now;
  }

  /** Something came, went, moved or was come back to: what gives anything to anybody waits anew. */
  arm(): void {
    this.#until = this.#now() + GUARD_MS;
  }

  get holds(): boolean {
    return this.#now() < this.#until;
  }
}

const words: Record<Verdict, string> = { deny: "Deny", cancel: "Cancel", dismiss: "Dismiss", allow_once: "Allow once", allow_always: "Always allow", approve: "Approve", sign: "Sign" };
const safe = (verdict: Verdict) => verdict === "deny" || verdict === "cancel" || verdict === "dismiss";
const said = (value: unknown) => typeof value === "string" && value !== "";

/** `value` as a card, or nothing when it is none. */
export function readCard(value: unknown): Card | undefined {
  if (!isObject(value)) return undefined;
  const { card, revision, kind, state, title, sentence, facts, verdicts: offered, signing, line, app, operation, payload } = value;
  const known = typeof kind === "string" && Object.hasOwn(kinds, kind);
  const may: readonly unknown[] = known ? kinds[kind as Kind] : [];
  const whole =
    known &&
    isCardId(card) &&
    Number.isSafeInteger(revision) &&
    ["open", "left", "settled", "expired", "withdrawn"].includes(state as string) &&
    said(title) &&
    [sentence, line, app, operation, payload].every((text) => text === undefined || typeof text === "string") &&
    Array.isArray(offered) &&
    offered.every((verdict) => may.includes(verdict)) &&
    // A card to sign that names nothing to sign is none. Neither is an ask that does not show what would be done,
    // nor an app's request that does not name its app, its operation and what exactly it would send.
    (offered.includes("sign") ? said(signing) : signing === undefined) &&
    // One that no longer waits needs none of it to be taken down.
    ((kind !== "ask" && kind !== "frame_request") || said(payload) || (state !== "open" && state !== "left")) &&
    (kind !== "frame_request" || (said(app) && said(operation))) &&
    Array.isArray(facts) &&
    facts.every((fact) => isObject(fact) && typeof fact.label === "string" && typeof fact.value === "string" && typeof fact.untrusted === "boolean");
  return whole ? (value as unknown as Card) : undefined;
}

export interface Answers {
  /** Sends the person's answer to the home. */
  settle(card: Card, verdict: Verdict): Promise<Outcome>;
  /** Takes the person to sign `card` with their account's key, or says why it cannot be signed here. */
  sign(card: Card): string | undefined;
  /** That a card is open and how many wait behind it. Never what one says. */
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
  take(item: unknown): void {
    const card = readCard(item);
    if (!card) return;
    // A card nobody was watching (`left`) waits for its answer as an open one does. One with no answer here is not asked.
    if ((card.state === "open" || card.state === "left") && card.verdicts.length > 0) this.#waiting.set(card.card, card);
    else this.#waiting.delete(card.card);
    this.#draw();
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
    this.#answers.state(first !== undefined, Math.max(0, this.#waiting.size - 1));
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
    const buttons = offered.map((verdict) => {
      const button = el("button", { type: "button", class: safe(verdict) ? "safe" : "approve" }, words[verdict]);
      button.addEventListener("click", () => void this.#answer(first, verdict, status));
      return button;
    });
    const facts = first.facts.flatMap((fact) => [el("dt", {}, fact.label), el("dd", fact.untrusted ? { class: "untrusted" } : {}, fact.value)]);
    // Each part is text and nothing else: who asks, the question, what would be done, and its facts.
    const part = (tag: "p" | "code" | "pre", cls: string, text?: string) => (text ? [el(tag, { class: cls }, text)] : []);
    this.dialog.setAttribute("class", `system ${first.kind}${first.line === "secret" ? " secret" : ""}`);
    this.dialog.replaceChildren(
      ...part("p", "from", first.app),
      el("h2", { id: "card-title" }, first.title),
      el("p", { id: "card-sentence" }, first.sentence ?? ""),
      ...part("code", "operation", first.operation),
      el("dl", {}, ...facts),
      ...part("pre", "untrusted", first.payload),
      status,
      el("div", { class: "answers" }, ...buttons),
    );
    if (!this.dialog.open) this.dialog.showModal();
    this.#answers.guard.arm();
    (buttons.find((button, at) => safe(offered[at] as Verdict)) ?? this.dialog).focus();
  }

  async #answer(card: Card, verdict: Verdict, status: HTMLElement): Promise<void> {
    if (this.#busy || (!safe(verdict) && this.#answers.guard.holds)) return;
    if (verdict === "sign") {
      // Leaving to sign holds the card to nothing: left, kept by the browser or stopped as it loads, it is answered again, its guard begun anew.
      this.#answers.guard.arm();
      return void (status.textContent = this.#answers.sign(card) ?? "");
    }
    this.#busy = true;
    const outcome = await this.#answers.settle(card, verdict);
    if (this.#shown !== card) return;
    this.#busy = false;
    if ("refusal" in outcome) {
      status.textContent = outcome.refusal.message;
      return;
    }
    if (this.#waiting.get(card.card) === card) this.#waiting.delete(card.card);
    this.#draw();
  }
}
