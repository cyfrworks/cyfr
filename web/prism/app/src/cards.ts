// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The cards of one thread, as the thread and its canvas both draw them.
// Whoever draws a card reads it of the home, one card to a call, and reads
// it again whenever the home says that the thread's cards changed. What a
// person answers or dismisses is an ordinary call too. A card carries no
// authority: nothing here settles anything of the kernel's.

import { type Child, type View, button, el, sure } from "./dom.ts";
import type { Act, Card } from "./gen/card.ts";
import { type Kernel, Refused } from "./kernel.ts";
import { drawn } from "./markdown.ts";
import { pill, when } from "./parts.ts";
import { reading } from "./reading.ts";
import { isShared, why } from "./thread.ts";

/**
 * A card as this page has it: being read, read, in the thread no more, or
 * not read. One that was read and could not be read again stands as it was
 * read, with why it may be another by now.
 */
export type Held = { state: "reading" } | { state: "read"; card: Card; unread?: string } | { state: "gone" } | { state: "failed"; why: string };

/** How many cards are read at once: each answer waits its turn on the page's one connection. */
const AT_ONCE = 4;

/** What is said where the home did nothing, since the card, or what it asks, is another by now. */
const CHANGED = "This card changed while you looked at it. Read it as it is now.";

export class Cards {
  readonly thread: string;
  /** Says why the thread's cards are followed no more, with the way to read them again, and is empty while they are followed. */
  readonly stopped = el("div", { class: "tc-stopped" });
  readonly #kernel: Pick<Kernel, "call" | "follow">;
  readonly #held = new Map<string, Held>();
  readonly #drawn = new Map<string, Set<(held: Held) => void>>();
  /** The cards to read, in the order they were asked for. */
  readonly #waiting: string[] = [];
  /** The cards being read, and whether each is to be read once more: what was asked for while it was read may be newer than the answer. */
  readonly #reading = new Map<string, boolean>();
  /** The revision the home took each card's last act at: nothing read as older than that is the card as it is. */
  readonly #acted = new Map<string, number>();
  #live: boolean;
  #ended = false;
  /** The hearing of the thread's cards changing, and whether it goes on. */
  #stream: ReturnType<typeof reading> | undefined;
  #follows = false;
  /** The cards as the stream said them when it began, until it has said them all. */
  readonly #pictured = new Map<string, Record<string, unknown>>();
  readonly #changed = new Set<() => void>();

  constructor(kernel: Pick<Kernel, "call" | "follow">, thread: string, live = true) {
    this.#kernel = kernel;
    this.thread = thread;
    this.#live = live;
    this.#follow();
  }

  /**
   * Hears of the home that a card of the thread changed, whoever changed
   * it. The home says that much and no more, so every card that is drawn is
   * read again: what the stream first says of the cards is read by nobody.
   */
  #follow(): void {
    if (!this.#live || this.#follows || this.#ended) return;
    this.#stream = reading(this.#kernel, "this thread’s cards", "cards.changes", { thread: this.thread }, {
      item: (item) => {
        if ("resync" in item) return this.#again();
        if ("snapshot" in item) return this.#compare();
        const { data } = item.item;
        if (data.kind === "reset") this.#again();
        else if (data.kind === "card" && typeof data.id === "string") this.#pictured.set(data.id, data);
      },
      reread: () => this.#again(),
      live: (is) => void (this.#follows = is),
    });
    this.stopped.replaceChildren(this.#stream.element);
  }

  /** The thread's cards changed: every card that is drawn is read again, and whoever waits on a second press is told. */
  #again(): void {
    for (const hears of [...this.#changed]) hears();
    for (const card of this.#drawn.keys()) this.read(card);
  }

  /**
   * The stream has said all the cards as they stood when it began. A card
   * that was read before that, and is not the same there, was changed
   * between the reading and the stream's beginning, which no later word of
   * the stream says: it is read again. So is one the stream does not draw,
   * which cannot be told to be the same.
   */
  #compare(): void {
    for (const card of this.#drawn.keys()) {
      const [held, said] = [this.#held.get(card), this.#pictured.get(card)];
      const same = held?.state === "read" && said !== undefined && said.revision === held.card.revision && said.stands === held.card.stands && said.waits === held.card.waits;
      if (!same) this.read(card);
    }
    this.#pictured.clear();
  }

  /** Tells `hears` whenever the home says that the thread's cards changed. Returns what ends the telling. */
  changed(hears: () => void): () => void {
    this.#changed.add(hears);
    return () => void this.#changed.delete(hears);
  }

  /** Tells `hears` how a card stands, now and whenever that is another, and reads the card where nobody has. Returns what ends the telling. */
  draw(card: string, hears: (held: Held) => void): () => void {
    const drawn = this.#drawn.get(card) ?? new Set();
    this.#drawn.set(card, drawn);
    drawn.add(hears);
    const held = this.#held.get(card);
    if (held) hears(held);
    else this.read(card);
    return () => {
      drawn.delete(hears);
      if (drawn.size > 0 || this.#drawn.get(card) !== drawn) return;
      this.#drawn.delete(card);
      this.#held.delete(card);
      this.#acted.delete(card);
    };
  }

  /** Reads a card anew. What is held of it stands until the home has answered. */
  read(card: string): void {
    if (this.#ended || !this.#drawn.has(card)) return;
    const held = this.#held.get(card);
    if (held?.state !== "read") this.#set(card, this.#live ? { state: "reading" } : { state: "failed", why: "This card is out of reach." });
    if (!this.#live) return;
    if (this.#reading.has(card)) this.#reading.set(card, true);
    else if (!this.#waiting.includes(card)) this.#waiting.push(card);
    this.#next();
  }

  /** The home is reached or lost, or was started again: what is drawn is read anew of the home that is there, and followed there. */
  reach(live: boolean, restarted: boolean): void {
    if (!restarted && live === this.#live) return;
    this.#live = live;
    if (restarted) {
      this.#stream?.end();
      this.#follows = false;
      this.stopped.replaceChildren();
      this.#pictured.clear();
    }
    this.#follow();
    if (live) this.#again();
  }

  /** Answers what a card asks. Resolves to why that was not done, or to nothing where it was. */
  answer(of: Card, picked: number[], words: string): Promise<string | undefined> {
    const { card, question } = of;
    if (question === undefined) return Promise.resolve("This card asks nothing.");
    return this.#act(of, { answer: { card, question, ...(picked.length > 0 ? { picked } : {}), ...(words === "" ? {} : { words }) } }, {});
  }

  /**
   * All that a dismissal of a card drops with it, or why that could not be
   * read. It may be read as newer than the card was: the home then refuses
   * the dismissal of the card as it was shown.
   */
  async within({ card }: Card): Promise<{ cards: Card[] } | { trouble: string }> {
    const within: Card[] = [];
    try {
      for (let after: string | undefined; ; ) {
        const { cards } = await this.#kernel.call("card.list", { thread: this.thread, inside: card, ...(after === undefined ? {} : { after }) });
        within.push(...cards.cards);
        after = cards.next;
        if (after === undefined) return { cards: within };
      }
    } catch (error) {
      return { trouble: why(error, "What is inside this card could not be read.") };
    }
  }

  /** Dismisses a card as it was shown, and what is inside it. Resolves to why that was not done, or to nothing where it was. */
  dismiss(of: Card): Promise<string | undefined> {
    return this.#act(of, { dismiss: { card: of.card, seen: of.revision, holds: of.holds } }, { stands: "dropped" });
  }

  /** Nobody looks at the thread any more. */
  end(): void {
    this.#ended = true;
    this.#stream?.end();
    this.#changed.clear();
    this.#drawn.clear();
    this.#waiting.length = 0;
  }

  /**
   * Does `act` on a card. What the home took is final here at once: the
   * card asks nothing more and stands as `settled` says, wherever it is
   * drawn, whatever becomes of the reading that follows.
   */
  async #act(of: Card, act: Act, settled: Partial<Card>): Promise<string | undefined> {
    const { card } = of;
    let trouble: string | undefined;
    try {
      const answer = await this.#kernel.call("card.act", { thread: this.thread, acts: [act] });
      if ("refused" in answer) trouble = CHANGED;
      else if (this.#drawn.has(card)) {
        const revision = answer.acted.cards[0]?.revision ?? of.revision;
        this.#acted.set(card, Math.max(revision, this.#acted.get(card) ?? 0));
        // It counts only where it is newer than what is shown: a card read as a later one meanwhile stands as it was read.
        const held = this.#held.get(card);
        if (!(held?.state === "read" && held.card.revision >= revision)) this.#set(card, { state: "read", card: { ...of, ...settled, waits: false, revision } });
      }
    } catch (error) {
      trouble = why(error, "That could not be done.");
    }
    // Done or not, the card is shown as the home has it now.
    this.read(card);
    return trouble;
  }

  #next(): void {
    while (this.#reading.size < AT_ONCE && this.#waiting.length > 0) {
      const card = this.#waiting.shift() as string;
      if (!this.#drawn.has(card)) continue;
      this.#reading.set(card, false);
      void this.#fetch(card).then((held) => {
        const again = this.#reading.get(card);
        this.#reading.delete(card);
        if (this.#ended) return;
        if (again && this.#live && this.#drawn.has(card)) this.#waiting.push(card);
        else if (this.#drawn.has(card) && !(held.state === "read" && held.card.revision < (this.#acted.get(card) ?? 0))) this.#set(card, held);
        this.#next();
      });
    }
  }

  async #fetch(card: string): Promise<Held> {
    try {
      const { cards } = await this.#kernel.call("card.list", { thread: this.thread, card });
      const [read] = cards.cards;
      return read?.card === card ? { state: "read", card: read } : { state: "gone" };
    } catch (error) {
      if (error instanceof Refused && error.refusal.reason === "thread_card_not_found") return { state: "gone" };
      const trouble = why(error, "This card could not be read.");
      const held = this.#held.get(card);
      return held?.state === "read" ? { ...held, unread: trouble } : { state: "failed", why: trouble };
    }
  }

  #set(card: string, held: Held): void {
    this.#held.set(card, held);
    for (const hears of [...(this.#drawn.get(card) ?? [])]) hears(held);
  }
}

/** How a card is drawn. */
export interface Shown {
  /** What the Aqua of a person is called. */
  aqua(person: string): string;
  /** What the thread says of the card where it was put, before the card is read. */
  placed?: { title: string; card_kind: string; by(): string };
  /**
   * It is drawn in a place that may cut it off: it is read there and no
   * more. Its person answers or dismisses it once it is opened whole, by
   * what stands beside that place.
   */
  brief?: true;
}

/** A card as it is drawn. */
export interface CardView extends View {
  /** Says anew who put it there: somebody is called something else by now. */
  named(): void;
}

/** Puts `parts` in place of what `into` holds. */
const shows = (into: HTMLElement, ...parts: Child[]): void => into.replaceChildren(...parts.filter((part) => part !== undefined && part !== false));

/** Each drawing of a question has choices of its own to press. */
let drawings = 0;

/**
 * One card of a thread, drawn: who put it there, what it says, how it
 * stands, what was answered, and what its person may answer or dismiss. It
 * is drawn anew whenever it is read as another, and what a person has picked
 * or written stays while the question is the one they are answering.
 */
export function cardView(cards: Cards, id: string, { aqua, placed, brief }: Shown): CardView {
  const shared = isShared(cards.thread);
  const head = el("div", { class: "tc-head" });
  const by = el("span", { class: "by" });
  const named = () => void (by.textContent = shown ? aqua(shown.by) : (placed?.by() ?? ""));
  const form = el("div", { class: "tc-form", hidden: "" });
  const said = el("p", { class: "tc-said quiet", role: "status" });
  const trouble = el("p", { class: "trouble", role: "alert" });
  const acts = el("div", { class: "acts", hidden: "" });
  /** What a dismissal drops with the card, from its first press on. */
  const goes = el("div", { class: "tc-goes", role: "status" });
  const element = el("div", { class: "thread-card", "data-card": id }, head, form, said, trouble, acts, goes);
  /** What is drawn, as it was written: what is read as the same is not drawn anew. */
  let was = "";
  /** The question the form is of. */
  let asked: string | undefined;
  /** The card as it is drawn. */
  let shown: Card | undefined;
  /** What is said under the card, and the question it is said of. What is said of the card itself is of none. */
  let word: { at: HTMLElement; of: string | undefined } | undefined;
  /** Which first press of Dismiss is the last: what an older one read, or one that was let go, is shown nowhere. */
  let presses = 0;
  // The second press sends the card that the first was of, and no newer.
  const dismiss: HTMLButtonElement = sure<Card>(
    "Dismiss",
    (of) => {
      release();
      return does(() => cards.dismiss(of), shared ? "Dismissed here for everyone." : "Dismissed. Your Aqua was told.", dismiss);
    },
    async () => {
      const of = shown;
      if (of === undefined) return undefined;
      const mine = ++presses;
      hush();
      goes.replaceChildren("Reading what is inside this card…");
      const within = await cards.within(of);
      if (mine !== presses) return undefined;
      if ("trouble" in within) {
        release();
        tell(trouble, within.trouble);
        return undefined;
      }
      shows(goes, ...(within.cards.length > 0 ? ["Dismissed with it:", el("ul", {}, ...within.cards.map(({ key, title }) => el("li", {}, `${key} · ${title}`)))] : []));
      // It is read in the note that asks for the second press.
      return { label: "Dismiss", seen: of, comes: goes };
    },
  );
  dismiss.setAttribute("title", "Drops this card, and what is inside it");
  /** Lets go of a first press, and of what it showed. */
  function release(): void {
    presses++;
    goes.replaceChildren();
    element.append(goes);
  }
  dismiss.addEventListener("blur", release);
  /** Takes a first press back: whatever became another since is not what was pressed for. The button asks anew, as when its person turns away from it. */
  const unpress = () => void dismiss.dispatchEvent(new Event("blur"));
  if (!brief) acts.append(dismiss);

  function hush(): void {
    word = undefined;
    said.textContent = trouble.textContent = "";
  }

  /** What is said of a question stands beside that question alone, and that it was answered beside none that waits. */
  function keep(): void {
    if (word?.of !== undefined && (shown?.question !== word.of || (word.at === said && shown.waits))) hush();
  }

  /** Says something under the card, in place of what was said there. */
  function tell(at: HTMLElement, words: string, of?: string): void {
    hush();
    word = { at, of };
    at.textContent = words;
    keep();
  }

  /** Does something with the card, or with the question `of` that it asks, and says beside it what came of that. */
  async function does(run: () => Promise<string | undefined>, done: string, busy: HTMLButtonElement, of?: string): Promise<void> {
    hush();
    busy.disabled = true;
    const refused = await run();
    busy.disabled = false;
    if (refused === undefined) tell(said, done, of);
    // That the card is another now is said beside what it is now.
    else tell(trouble, refused, refused === CHANGED ? undefined : of);
  }

  /** The form of what a card asks: its choices, and words beside or in place of them. */
  function question(card: Card): void {
    const name = `tc-${++drawings}`;
    const choices = (card.choices ?? []).map((choice) => {
      const input = el("input", { type: card.asks === "one" ? "radio" : "checkbox", name });
      return { input, label: el("label", { class: "tc-choice" }, input, el("span", {}, choice)) };
    });
    const picks = choices.length > 0;
    const words = el("textarea", { rows: "2", maxlength: "4096", "aria-label": picks ? "Words with your answer" : "Your answer", placeholder: picks ? "Add a few words, if you like" : "Write your answer" });
    const send: HTMLButtonElement = button("Answer", () => {
      const picked = choices.flatMap(({ input }, at) => (input.checked ? [at] : []));
      const written = words.value.trim();
      if (picked.length === 0 && written === "") return tell(trouble, picks ? "Pick an answer, or write one." : "Write an answer first.", card.question);
      return does(() => cards.answer(card, picked, written), shared ? "Answered here for everyone. Nobody’s Aqua was started." : "Told your Aqua.", send, card.question);
    }, { class: "send" });
    shows(
      form,
      picks && el("div", { class: "tc-choices", role: card.asks === "one" ? "radiogroup" : "group", "aria-label": card.asks === "one" ? "Pick one" : "Pick any" }, ...choices.map(({ label }) => label)),
      words,
      el("div", { class: "form-actions" }, send),
    );
  }

  function draw(held: Held): void {
    const now = JSON.stringify(held);
    if (now === was) return;
    was = now;
    const card = held.state === "read" ? held.card : undefined;
    const waits = card?.waits === true && card.question !== undefined;
    // Where it may be cut off, it is opened before anything is done with it.
    const asking = !brief && waits ? card : undefined;
    if (asking?.question !== asked) {
      asked = asking?.question;
      form.hidden = asking === undefined;
      if (asking) question(asking);
      else form.replaceChildren();
    }
    // The card is another than the one a first press was of, and may ask another question than what is said under it is of.
    unpress();
    shown = card;
    named();
    keep();
    acts.hidden = brief === true || card?.stands !== "open";
    if (card === undefined) {
      const title = placed && el("h3", {}, placed.title);
      const kind = placed && el("p", { class: "tc-kind quiet" }, placed.card_kind);
      if (held.state === "failed") return shows(head, placed && by, kind, title, el("p", { class: "trouble", role: "alert" }, held.why), button("Try again", () => cards.read(id)));
      return shows(head, placed && by, kind, title, el("p", { class: "quiet", role: "status" }, held.state === "gone" ? "This card is in this thread no more." : "Reading this card…"));
    }
    const { answer } = card;
    const stands = card.stands === "done" ? pill("Done", "good") : card.stands === "dropped" ? pill(card.mark === "dropped" ? "Dropped" : "Dismissed") : waits ? pill(shared ? "Waits for an answer" : "Waits for you", "warn") : undefined;
    shows(
      head,
      by,
      el("p", { class: "tc-kind quiet" }, `${card.card_kind} · ${card.key}`, stands),
      el("h3", {}, card.title),
      card.text !== "" && el("div", { class: "tc-text" }, ...drawn(card.text)),
      answer && el("p", { class: "tc-answer" }, el("strong", {}, "Answered"), ` ${[...answer.picked, ...(answer.words === "" ? [] : [answer.words])].join(" · ")}`, el("span", { class: "quiet" }, ` · ${when(answer.at)}`)),
      ...(held.state === "read" && held.unread !== undefined ? [el("p", { class: "trouble", role: "alert" }, `${held.unread} It may be another by now.`), button("Read again", () => cards.read(id))] : []),
    );
  }

  // A card that comes into this one changes nothing this one says, and is dropped with it: the home's word that the cards changed takes a first press back too.
  const unheard = cards.changed(unpress);
  const undrawn = cards.draw(id, draw);
  return {
    element,
    named,
    end() {
      unpress();
      unheard();
      undrawn();
    },
  };
}
