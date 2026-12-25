// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The System Layer: the cards the home asks its person, one at a time, in a
// dialog of the browser's top layer that no frame can draw over. A card is
// shown as the home stored it, in plain text, with the answers it offers
// and no others, and what its person chose goes back to the home.

import { el, trapFocus } from "./dom.ts";
import { isObject } from "./wire/port.ts";
import type { Outcome } from "./sync.ts";

export const verdicts = ["deny", "allow_once", "allow_always", "cancel", "sign"] as const;
export type Verdict = (typeof verdicts)[number];

export interface Fact {
  label: string;
  value: string;
  /** Written by an outsider: text that may say anything. */
  untrusted: boolean;
}

/** One item of `system.cards`. */
export interface Card {
  card: string;
  revision: number;
  kind: "line" | "fresh_confirmation";
  state: "open" | "left" | "settled" | "expired" | "withdrawn";
  title: string;
  sentence?: string;
  facts: Fact[];
  verdicts: Verdict[];
  /** What the account's pages sign, with `sign` among the verdicts. */
  signing?: string;
}

/** An approving answer takes no click this soon after its card is shown. */
export const GUARD_MS = 400;

const words: Record<Verdict, string> = {
  deny: "Deny",
  cancel: "Cancel",
  allow_once: "Allow once",
  allow_always: "Always allow",
  sign: "Sign",
};
const safe = (verdict: Verdict) => verdict === "deny" || verdict === "cancel";
const isVerdict = (value: unknown): value is Verdict => (verdicts as readonly unknown[]).includes(value);

/** `value` as a card, or nothing when it is none. */
export function readCard(value: unknown): Card | undefined {
  if (!isObject(value)) return undefined;
  const { card, revision, kind, state, title, sentence, facts, verdicts: offered, signing } = value;
  const whole =
    typeof card === "string" &&
    Number.isSafeInteger(revision) &&
    (kind === "line" || kind === "fresh_confirmation") &&
    ["open", "left", "settled", "expired", "withdrawn"].includes(state as string) &&
    typeof title === "string" &&
    (sentence === undefined || typeof sentence === "string") &&
    Array.isArray(offered) &&
    offered.every(isVerdict) &&
    // A card to sign that names nothing to sign is none.
    (offered.includes("sign") ? typeof signing === "string" && signing !== "" : signing === undefined) &&
    Array.isArray(facts) &&
    facts.every(
      (fact) =>
        isObject(fact) &&
        typeof fact.label === "string" &&
        typeof fact.value === "string" &&
        typeof fact.untrusted === "boolean",
    );
  return whole ? (value as unknown as Card) : undefined;
}

export interface Answers {
  /** Sends the person's answer to the home. */
  settle(card: Card, verdict: Verdict): Promise<Outcome>;
  /** Takes the person to sign `card` with their account's key, or says why it cannot be signed here. */
  sign(card: Card): string | undefined;
  /** That a card is open and how many wait behind it. Never what one says. */
  state(open: boolean, waiting: number): void;
  now(): number;
}

export class SystemLayer {
  readonly dialog = el("dialog", { class: "system", tabindex: "-1", "aria-labelledby": "card-title", "aria-describedby": "card-sentence" });
  readonly #waiting = new Map<string, Card>();
  readonly #answers: Answers;
  #shown: Card | undefined;
  #armedAt = 0;
  #busy = false;

  constructor(answers: Answers) {
    this.#answers = answers;
    // Only an answer closes a card.
    this.dialog.addEventListener("cancel", (event) => event.preventDefault());
    trapFocus(this.dialog, () => [...this.dialog.querySelectorAll("button")]);
  }

  get open(): boolean {
    return this.#waiting.size > 0;
  }

  /** One item of the stream: a card to show, or the end of one. */
  take(item: unknown): void {
    const card = readCard(item);
    if (!card) return;
    // A card nobody was watching (`left`) waits for its answer as an open one does.
    if (card.state === "open" || card.state === "left") this.#waiting.set(card.card, card);
    else this.#waiting.delete(card.card);
    this.#draw();
  }

  /** The card moved or was out of sight: its approving answers wait anew. */
  rearm(): void {
    this.#armedAt = this.#answers.now() + GUARD_MS;
  }

  /** Puts an open card over whatever else the kernel opened since. */
  raise(): void {
    if (!this.dialog.open) return;
    this.dialog.close();
    this.dialog.showModal();
    this.rearm();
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
    const facts = first.facts.flatMap((fact) => [
      el("dt", {}, fact.label),
      el("dd", fact.untrusted ? { class: "untrusted" } : {}, fact.value),
    ]);
    this.dialog.replaceChildren(
      el("h2", { id: "card-title" }, first.title),
      el("p", { id: "card-sentence" }, first.sentence ?? ""),
      el("dl", {}, ...facts),
      status,
      el("div", { class: "answers" }, ...buttons),
    );
    if (!this.dialog.open) this.dialog.showModal();
    this.#armedAt = this.#answers.now() + GUARD_MS;
    (buttons.find((button, at) => safe(offered[at] as Verdict)) ?? this.dialog).focus();
  }

  async #answer(card: Card, verdict: Verdict, status: HTMLElement): Promise<void> {
    if (this.#busy || (!safe(verdict) && this.#answers.now() < this.#armedAt)) return;
    this.#busy = true;
    if (verdict === "sign") {
      const why = this.#answers.sign(card);
      if (why === undefined) return;
      this.#busy = false;
      status.textContent = why;
      return;
    }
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
