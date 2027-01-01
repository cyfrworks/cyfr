// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The System Layer: the cards the home asks its person, one at a time, what
// they asked for here first and then in the order they came, and what they
// chose goes back to the home. A card that is not of what they are at can be
// set aside, and waits.

import { type Card, CardDialog, type Verdict, readCard, runsOut } from "./card.ts";
import type { Guard } from "./guard.ts";
import type { Outcome } from "./outcome.ts";

export interface Answers {
  /** Sends the person's answer to the home. */
  settle(card: Card, verdict: Verdict): Promise<Outcome>;
  /** Has the device removed that `card` tells of, which its person signs for. */
  removes(card: Card): Promise<Outcome>;
  /** Takes the person to sign `card` with their account's key, or says why it cannot be signed here. */
  sign(card: Card): string | undefined;
  /** Whether `card` is asked in the place of one its person signed. */
  isAgain(card: Card): boolean;
  /** Whether what its person filled in to a form goes with `card`. */
  isFilled(card: Card): boolean;
  /** Whether a card is open, and how many wait, that one among them. Never what one says. */
  state(open: boolean, waiting: number): void;
  guard: Guard;
  /** A card is shown, now: who is signed in is read anew for it. */
  shown(): void;
  /** Whether a call of this tab's own waits for `card`: such a card is not set aside. */
  own(card: Card): boolean;
  /** Whether `card` is signed by what its person brought here for it. */
  signed(card: Card): boolean;
  /** `card`, which its person was looking at, is over, and not by their answer here. */
  over(card: Card): void;
  /** How many cards its person set aside, and the soonest any of them runs out, where one does. */
  later(count: number, until: number | undefined): void;
}

export class SystemLayer {
  readonly #asked: CardDialog;
  readonly dialog: CardDialog["dialog"];
  readonly notice: CardDialog["notice"];
  readonly whose: CardDialog["whose"];
  readonly #waiting = new Map<string, Card>();
  readonly #answers: Answers;
  /** The cards its person set aside, for as long as this page lives: each waits, and none is shown until they are taken up again. */
  readonly #aside = new Set<string>();
  /** The cards whose answer here is on its way to the home, each with how it ended, once that was told meanwhile. */
  readonly #pressed = new Map<string, Card | undefined>();
  /** The cards whose answer here the home took. */
  readonly #taken = new Set<string>();

  constructor(answers: Answers) {
    this.#answers = answers;
    this.#asked = new CardDialog({
      guard: answers.guard,
      shown: () => answers.shown(),
      answered: (card, verdict) => void this.#answer(card, verdict),
      later: ({ card }) => {
        this.#aside.add(card);
        this.#draw();
      },
      removes: (card) => void this.#removes(card),
    });
    ({ dialog: this.dialog, notice: this.notice, whose: this.whose } = this.#asked);
  }

  /** Whether a card is asked now: one that waits and was not set aside. */
  get open(): boolean {
    return this.#first() !== undefined;
  }

  /** The card that is asked, of those that wait and were not set aside: one that a call of this tab's own waits for, before those of whatever else is at work, however many it asks. Then the first. */
  #first(): Card | undefined {
    const asked = [...this.#waiting.values()].filter(({ card }) => !this.#aside.has(card));
    return asked.find((card) => card.verdicts.includes("sign") && this.#answers.own(card)) ?? asked[0];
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
    if ((card.state === "open" || card.state === "left") && card.verdicts.length > 0) {
      // What is to be signed and was begun elsewhere, in the app or in another tab, does not come up by itself: it starts set aside, counted, and may be signed here once its person takes it up.
      if (!this.#waiting.has(card.card) && card.verdicts.includes("sign") && !this.#answers.own(card)) this.#aside.add(card.card);
      this.#waiting.set(card.card, card);
    }
    else {
      if (this.#asked.card?.card === card.card) this.#ends(card);
      this.#taken.delete(card.card);
      this.#waiting.delete(card.card);
      // A card that is over is set aside no more.
      this.#aside.delete(card.card);
    }
    this.#draw();
    return card;
  }

  /** Says how `card` ended, which its person was looking at, where that was not by their answer here: whether it was is known once the home has said what became of it. */
  #ends(card: Card): void {
    if (this.#pressed.has(card.card)) this.#pressed.set(card.card, card);
    else if (!this.#taken.has(card.card) && !this.#answers.signed(card)) this.#answers.over(card);
  }

  /** Puts an open card over what the kernel itself opened since. */
  raise(): void {
    this.#asked.raise();
  }

  /** A call of this tab's own came to wait for `card`, the first for it or in the place of one that was signed. The card is set aside no more, and where it is shown already it is drawn as what it is now, its approving answers waiting anew. */
  anew(card: string): void {
    const wasAside = this.#aside.delete(card);
    const isAsked = this.#asked.card?.card === card;
    if (wasAside || isAsked) this.#draw(isAsked);
  }

  /** Nothing is asked any more: the cards are read anew from their start, where the session goes on. What was set aside stays so for the card that is told again; with the session `over`, that is forgotten too. */
  clear(over = false): void {
    this.#waiting.clear();
    for (const held of [this.#pressed, this.#taken]) held.clear();
    if (over) this.#aside.clear();
    this.#draw();
  }

  /** Says how long the card that is asked, and the first that runs out of those that were set aside, may still be answered. It is said again as time passes. */
  passes(): void {
    this.#asked.passes();
    // What was set aside is counted while it is known to wait: over a gap in the stream it is kept, and counted again as its card is told again.
    const aside = [...this.#aside].flatMap((card) => this.#waiting.get(card) ?? []);
    const until = aside.flatMap((card) => runsOut(card) ?? []);
    this.#answers.later(aside.length, until.length > 0 ? Math.min(...until) : undefined);
  }

  /** Shows the card that is asked now, `anew` where it is the one that is shown already. */
  #draw(anew = false): void {
    const first = this.#first();
    this.#answers.state(first !== undefined, this.#waiting.size);
    this.passes();
    if (!first) return this.#asked.shut();
    const { card: shown } = this.#asked;
    if (!anew && shown?.card === first.card && shown.revision === first.revision) return;
    // One whose call waits in this very tab is not set aside: its person has just asked for it here, and Cancel takes them back to what they asked it from.
    this.#asked.show(first, { again: this.#answers.isAgain(first), aside: !this.#answers.own(first), filled: this.#answers.isFilled(first) });
  }

  /** Asks for the device that `card` tells of to be removed. The card to sign comes before it, and it goes once the device is gone. */
  async #removes(card: Card): Promise<void> {
    const outcome = await this.#answers.removes(card);
    if (this.#asked.card !== card) return;
    this.#asked.says("refusal" in outcome && outcome.refusal.class !== "confirmation_required" ? outcome.refusal.message : "");
  }

  async #answer(card: Card, verdict: Verdict): Promise<void> {
    if (verdict === "sign") {
      // Leaving to sign holds the card to nothing: left, kept by the browser or stopped as it loads, it is answered again, its guard begun anew.
      this.#answers.guard.arm();
      return this.#asked.says(this.#answers.sign(card) ?? "");
    }
    this.#pressed.set(card.card, undefined);
    const outcome = await this.#answers.settle(card, verdict);
    const end = this.#pressed.get(card.card);
    this.#pressed.delete(card.card);
    if (!("refusal" in outcome)) {
      if (!end) this.#taken.add(card.card);
    // Where the home's word was lost on its way, a card that was answered so is taken to be answered by this.
    } else if (end && (end.verdict !== verdict || outcome.refusal.class === "conflict")) this.#answers.over(end);
    if (this.#asked.card !== card) return;
    if ("refusal" in outcome) return this.#asked.says(outcome.refusal.message);
    this.#asked.says("");
    // It may have come again meanwhile as it was: another place put it away.
    if (this.#waiting.get(card.card)?.revision === card.revision) this.#waiting.delete(card.card);
    this.#draw();
  }
}
