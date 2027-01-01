// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The System Layer: the cards the home asks its person, one at a time, what
// they asked for here first and then in the order they came, and what they
// chose goes back to the home. A card that is not of what they are at can be
// set aside, and waits.

import { type Card, CardDialog, type Verdict, readCard, runsOut } from "./card.ts";
import { type Course, type Step, after, answerOf, begun, cameOf, isThrough, lineOf, wordsOf } from "./course.ts";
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
  /** A card that its person was looking at is over, and not by their answer here, or what they answered did not settle it and it stands there no more to say so: `line` says what it asked, and what came of it. */
  over(line: string): void;
  /** How many cards its person set aside, and the soonest any of them runs out, where one does. */
  later(count: number, until: number | undefined): void;
}

export class SystemLayer {
  readonly #asked: CardDialog;
  readonly dialog: CardDialog["dialog"];
  readonly notice: CardDialog["notice"];
  readonly whose: CardDialog["whose"];
  /** What was heard of each card that is not through yet, in the order they came. */
  readonly #courses = new Map<string, Course>();
  readonly #answers: Answers;
  /** The cards its person set aside, for as long as this page lives: each waits, and none is shown until they are taken up again. */
  readonly #aside = new Set<string>();
  /** How many answers were sent: each is known by its number. */
  #sent = 0;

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

  /** Whether a card stands there now: one that waits and was not set aside, or the one that its person hears the end of. */
  get open(): boolean {
    return this.#ending() !== undefined || this.#first() !== undefined;
  }

  /** What the home said of the card that stands there as it called it over, until the stream tells how it ended: no other takes its place before. */
  #ending(): string | undefined {
    const { card } = this.#asked;
    const course = card && this.#courses.get(card.card);
    return course && wordsOf(course);
  }

  /** The card that is asked, of those that wait and were not set aside: one that a call of this tab's own waits for, before those of whatever else is at work, however many it asks. Then the first. */
  #first(): Card | undefined {
    const asked = this.#waiting().filter(({ card }) => !this.#aside.has(card));
    return asked.find((card) => card.verdicts.includes("sign") && this.#answers.own(card)) ?? asked[0];
  }

  /** How many cards wait, those that were set aside among them. */
  get waiting(): number {
    return this.#waiting().length;
  }

  /** The cards that may be answered here now. */
  #waiting(): Card[] {
    return [...this.#courses.values()].flatMap(({ card }) => card ?? []);
  }

  /** Goes on with what is heard of `card`, and says how it ended where that is known by this. */
  #goes(card: string, step: Step, title = ""): void {
    const was = this.#courses.get(card) ?? begun(title);
    const is = after(was, step);
    const says = lineOf(is);
    const now = says ? { ...is, said: says.said } : is;
    // One that waits again, as after the stream began anew, has its place by when it is told.
    if (isThrough(now) || (!was.card && now.card)) this.#courses.delete(card);
    if (!isThrough(now)) this.#courses.set(card, now);
    if (says) this.#answers.over(says.line);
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
    const isOver = card.state !== "open" && card.state !== "left";
    // What is to be signed and was begun elsewhere, in the app or in another tab, does not come up by itself: it starts set aside, counted, and may be signed here once its person takes it up.
    if (!isOver && !this.#courses.get(card.card)?.card && card.verdicts.includes("sign") && !this.#answers.own(card)) this.#aside.add(card.card);
    // A card that is over is set aside no more.
    if (isOver) this.#aside.delete(card.card);
    if (isOver && this.#answers.signed(card)) this.#goes(card.card, { signed: true }, card.title);
    this.#goes(card.card, { told: card }, card.title);
    this.#draw();
    return card;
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

  /** Nothing is asked any more: the cards are read anew from their start, where the session goes on. What was set aside stays so for the card that is told again, and what was answered is heard of yet; with the session `over`, all of that is forgotten. */
  clear(over = false): void {
    if (over) for (const held of [this.#courses, this.#aside]) held.clear();
    else for (const card of [...this.#courses.keys()]) this.#goes(card, { restarted: true });
    this.#draw();
  }

  /** Says how long the card that is asked, and the first that runs out of those that were set aside, may still be answered. It is said again as time passes. */
  passes(): void {
    this.#asked.passes();
    // What was set aside is counted while it is known to wait: over a gap in the stream it is kept, and counted again as its card is told again.
    const aside = [...this.#aside].flatMap((card) => this.#courses.get(card)?.card ?? []);
    const until = aside.flatMap((card) => runsOut(card) ?? []);
    this.#answers.later(aside.length, until.length > 0 ? Math.min(...until) : undefined);
  }

  /** Shows the card that is asked now, `anew` where it is the one that is shown already. */
  #draw(anew = false): void {
    const first = this.#first();
    const ending = this.#ending();
    this.#answers.state(ending !== undefined || first !== undefined, this.waiting);
    this.passes();
    if (ending !== undefined) return this.#asked.ends(ending);
    const { card: shown } = this.#asked;
    // One that may still be answered, and another stands in its place or none, was left by its person. One that may not be is theirs to hear of.
    if (shown && shown.card !== first?.card && this.#courses.get(shown.card)?.card) this.#goes(shown.card, { seen: false });
    if (!first) return this.#asked.shut();
    this.#goes(first.card, { seen: true });
    if (!anew && shown?.card === first.card && shown.revision === first.revision) return;
    // One whose call waits in this very tab is not set aside: its person has just asked for it here, and Cancel takes them back to what they asked it from.
    this.#asked.show(first, { again: this.#answers.isAgain(first), aside: !this.#answers.own(first), filled: this.#answers.isFilled(first) });
  }

  /** Whether the question of `card` stands there, as it was asked: the stream may have told it anew since. */
  #isShown({ card, revision }: Card): boolean {
    const { card: shown } = this.#asked;
    return shown?.card === card && shown.revision === revision;
  }

  /** Asks for the device that `card` tells of to be removed. The card to sign comes before it, and it goes once the device is gone. */
  async #removes(card: Card): Promise<void> {
    const outcome = await this.#answers.removes(card);
    if (this.#isShown(card)) this.#asked.says("refusal" in outcome && outcome.refusal.class !== "confirmation_required" ? outcome.refusal.message : "");
  }

  async #answer(card: Card, verdict: Verdict): Promise<void> {
    if (verdict === "sign") {
      // Leaving to sign holds the card to nothing: left, kept by the browser or stopped as it loads, it is answered again, its guard begun anew.
      this.#answers.guard.arm();
      return this.#asked.says(this.#answers.sign(card) ?? "");
    }
    const sent = ++this.#sent;
    this.#goes(card.card, { sent, revision: card.revision, verdict });
    const outcome = await this.#answers.settle(card, verdict);
    const as = cameOf(outcome);
    // A session that is over since has nothing of it.
    if (!this.#courses.has(card.card)) return;
    this.#goes(card.card, { came: sent, as });
    const course = this.#courses.get(card.card);
    const what = answerOf(course, card.revision, as);
    this.#draw();
    if (what === undefined) return;
    // The question that was answered says so where it stands, drawn anew since or not, and waits on for an answer that is on its way still. Anywhere else it is said by its name.
    if (!course?.card || !this.#isShown(card)) this.#answers.over(`${card.title}: ${what}`);
    else if ([...course.sent.values()].some(({ revision }) => revision === card.revision)) this.#asked.waits(what);
    else this.#asked.says(what);
  }
}
