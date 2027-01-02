// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// One card, as its person is asked it: in plain text, as the home stored it,
// in a dialog of the browser's top layer that no frame can draw over, with
// the answers it offers and no others. Which card is asked, and what becomes
// of an answer, is for whoever shows it.

import { systemVerdict } from "../../shared/src/gen/words.ts";
import { quoted } from "../../shared/src/names.ts";
import { el, trapFocus } from "./dom.ts";
import { kinds } from "./gen/cards.ts";
import type { Guard } from "./guard.ts";
import { isObject } from "./wire/port.ts";
import { isCardId } from "./wire/rejection.ts";

export type Kind = keyof typeof kinds;
export type Verdict = (typeof kinds)[Kind][number];

export interface Fact {
  label: string;
  value: string;
  /** Written by an outsider: text that may say anything. */
  untrusted: boolean;
  /** How something is done and never what: nobody has to judge it. */
  aside?: boolean;
}

/** Where a card was answered: on a device or in a chat by its name, or in a browser by the address it was at. */
export interface AnsweredOn {
  kind: "device" | "browser" | "chat";
  name: string;
}

/** What a file is written with, as a home shows it: parts of the text, each with what becomes of it, and what is said of it beside them. */
export interface Writes {
  parts: { is: (typeof becomes)[number]; text: string }[];
  beside?: string;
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
  /** When it was asked, of one that was left for its person, who was not there, and of news, when that came. */
  asked_at?: number;
  /** What it was answered with, once it was, and where. */
  verdict?: Verdict;
  answered_on?: AnsweredOn;
  /** What is so still, of a change that nobody signed for. */
  undone?: string;
  /** What the account's pages sign, with `sign` among the verdicts. */
  signing?: string;
  /** Which of the lines a line is: one of `secret` asks to disclose one. */
  line?: string;
  /** What exactly would be done, as it would be sent: text of an outsider's. */
  payload?: string;
  /** What a file would be written with. */
  writes?: Writes;
  /** The device that news is of, by its key and the name its person knows it by: they may have it removed from there. */
  device?: { key: string; name: string };
}

const becomes = ["new", "gone", "same", "left_out"] as const;
const words: Record<Verdict, string> = { deny: "Deny", cancel: "Cancel", dismiss: "Dismiss", allow_once: "Allow once", allow_always: "Always allow", sign: "Sign" };
const safe = (verdict: Verdict) => verdict === "deny" || verdict === "cancel" || verdict === "dismiss";
const said = (value: unknown) => typeof value === "string" && value !== "";

/** Under how much time what is left is said in seconds, which count down. */
const SHORT_MS = 2 * 60_000;
/** Until when, by its reader's own clock, as every other time they read here: the time alone `today`, and the day before it on any other. */
const until = (day: Date, today: boolean): string => `until ${today ? "" : `${day.toLocaleDateString(undefined, { day: "numeric", month: "short" })}, `}${day.toLocaleTimeString(undefined, { timeStyle: "short" })}`;
/** How long something may still be answered that runs out at `deadline`, by this browser's clock: to the second that has begun, and nothing once that is over. What came of it then is the home's to say, however long that takes. */
export function lasts(deadline: number): string | undefined {
  const left = deadline - Date.now();
  if (left >= SHORT_MS) return until(new Date(deadline), new Date(deadline).toDateString() === new Date().toDateString());

  const seconds = secondsTo(deadline);
  return seconds > 0 ? `for ${seconds} more second${seconds === 1 ? "" : "s"}` : undefined;
}
/** How many seconds there are to `deadline`, by this browser's clock, with the one that has begun. */
export const secondsTo = (deadline: number): number => Math.max(0, Math.ceil((deadline - Date.now()) / 1_000));
/** Until when `card` may be answered, where it asks something and runs out at a time there is: what a home says may be any number. News asks nothing. */
export const runsOut = ({ kind, deadline }: Card): number | undefined => (kind === "news" || deadline === undefined || Number.isNaN(new Date(deadline).getTime()) ? undefined : deadline);
/** The longest that `lasts` says of each kind. What it stands in keeps room for them, so that nothing moves as one takes the place of another. */
export const LONGEST = [`for ${SHORT_MS / 1_000} more seconds`, until(new Date(2000, 8, 30, 22, 0), false)] as const;
/** What a card says once its time is over: the longest of all it says of its time. */
const OVER = "Time’s up. Waiting for this CYFR to say what happened.";

/** What a card longer than its window says until its person has had its end before them. */
const MORE = "More below. Read to the end first.";

/** How a card was answered, by its verdict: once and always are not the same to whoever pressed something else. */
const answered: Record<Verdict, string> = systemVerdict;
/** The same as a sentence begins, where the home may have told of none. */
export const answeredBy = (verdict: Verdict | undefined): string => {
  const said = verdict === undefined ? "answered" : answered[verdict];
  return said.charAt(0).toUpperCase() + said.slice(1);
};

/** What is said of a card that is over, which its person was looking at and did not answer here: what became of it and where, and what is so still. */
export function howEnded({ state, verdict, answered_on: on, undone }: Pick<Card, "state" | "verdict" | "answered_on" | "undone">): [title: string, sentence: string] {
  if (state === "expired") return ["Too late to answer", undone ?? "Nothing was allowed."];
  if (state === "withdrawn") return ["No longer asked", undone ?? ""];
  const where = on === undefined ? "somewhere else" : on.kind === "device" ? `on ${quoted(on.name)}` : on.kind === "browser" ? `in a browser at ${on.name}` : `in ${on.name}`;
  return [`${answeredBy(verdict)} ${where}`, verdict === "cancel" || verdict === "deny" ? (undone ?? "It wasn’t done.") : "Nothing more to do here."];
}
/** What is said once before a card is cancelled that goes with what its person filled in to a form. */
const GOES = "Press Cancel again to discard what you filled in.";

/** The most letters of a name that stand on a key. */
const MOST_ON_A_KEY = 20;
/** What is said of a card that is asked in the place of one that was signed. */
const CHANGED = "Nothing was done: this request changed after you signed, or timed out. This is how it stands now.";

/** The most of what a file is written with that a card brings: all of it in bytes, as it is sent, its parts, and the characters of what is said beside them (`limits` of `system_cards.json`). */
export const MOST = { bytes: 65_536, parts: 600, beside: 600 } as const;
const isWrites = (value: unknown): boolean =>
  isObject(value) &&
  Object.keys(value).every((name) => name === "parts" || name === "beside") &&
  (value.beside === undefined || (said(value.beside) && [...(value.beside as string)].length <= MOST.beside)) &&
  Array.isArray(value.parts) &&
  value.parts.length <= MOST.parts &&
  value.parts.every((part) => isObject(part) && Object.keys(part).length === 2 && becomes.includes(part.is as never) && typeof part.text === "string") &&
  new TextEncoder().encode(JSON.stringify(value)).length <= MOST.bytes;

/** How much of a file stands on its card until its person asks for all of it, and how much of that at most are lines that only surround what changes. */
const FIRST = { lines: 10, letters: 800 };
const AROUND = { lines: 4, letters: 300 };
/** The first parts of what a file is written with, and how many lines are not whole among them. A few lines more than it are no reason to ask. What changes comes before what surrounds it: a line of that which has no room waits for the whole. */
export function firsts(parts: Writes["parts"]): { first: Writes["parts"]; more: number } {
  const lines = parts.flatMap(({ is, text }, at) => text.split("\n").map((line) => ({ is, at, letters: [...line] })));
  const letters = lines.reduce((all, line) => all + line.letters.length, 0);
  if (lines.length <= FIRST.lines + 2 && letters <= FIRST.letters) return { first: parts, more: 0 };
  const first: Writes["parts"] = [];
  const around = { ...AROUND };
  let [left, room, whole, last] = [FIRST.letters, FIRST.lines, 0, -1];
  for (const { is, at, letters: line } of lines) {
    if (is === "same" || is === "left_out") {
      if (around.lines === 0 || line.length > around.letters) continue;
      around.lines--;
      around.letters -= line.length;
    }
    if (room-- === 0) break;
    const text = line.slice(0, left).join("");
    const part = first.at(-1);
    if (at === last && part) part.text += `\n${text}`;
    else first.push({ is, text });
    last = at;
    if (line.length > left) break;
    whole++;
    left -= line.length;
    if (left === 0) break;
  }
  return { first, more: lines.length - whole };
}

/** `value` as a card, or nothing when it is none. */
export function readCard(value: unknown): Card | undefined {
  if (!isObject(value)) return undefined;
  const { card, revision, kind, state, title, sentence, facts, verdicts: offered, deadline, signing, line, payload, writes, device, asked_at, answered_on: on, undone } = value;
  const known = typeof kind === "string" && Object.hasOwn(kinds, kind);
  const may: readonly unknown[] = known ? kinds[kind as Kind] : [];
  const whole =
    known &&
    isCardId(card) &&
    Number.isSafeInteger(revision) &&
    ["open", "left", "settled", "expired", "withdrawn"].includes(state as string) &&
    said(title) &&
    (asked_at === undefined || (Number.isSafeInteger(asked_at) && (asked_at as number) >= 0)) &&
    [sentence, line, payload, undone].every((text) => text === undefined || typeof text === "string") &&
    (on === undefined || (isObject(on) && ["device", "browser", "chat"].includes(on.kind as string) && said(on.name))) &&
    (deadline === undefined || Number.isSafeInteger(deadline)) &&
    (writes === undefined || isWrites(writes)) &&
    Array.isArray(offered) &&
    offered.every((verdict) => may.includes(verdict)) &&
    // A card to sign that names nothing to sign is none. Neither is an ask that does not show what would be done.
    (offered.includes("sign") ? said(signing) : signing === undefined) &&
    // What may be removed from a card is the device it tells of, where it may be answered.
    (device === undefined || (kind === "news" && offered.length > 0 && isObject(device) && said(device.key) && said(device.name))) &&
    // One that no longer waits needs none of it to be taken down.
    (kind !== "ask" || said(payload) || (state !== "open" && state !== "left")) &&
    Array.isArray(facts) &&
    facts.every((fact) => isObject(fact) && typeof fact.label === "string" && typeof fact.value === "string" && typeof fact.untrusted === "boolean" && (fact.aside === undefined || typeof fact.aside === "boolean"));
  return whole ? (value as unknown as Card) : undefined;
}

/** What stands behind the name of whatever somebody else wrote, as a chat has it too (`prima::chat`). */
const NOT_CHECKED = " (not checked by CYFR)";
/** What a card says, each fact under its name. */
export const drawn = (facts: readonly Pick<Card["facts"][number], "label" | "value" | "untrusted">[]): HTMLElement[] =>
  facts.flatMap(({ label, value, untrusted }) => [el("dt", {}, untrusted ? label + NOT_CHECKED : label), el("dd", untrusted ? { class: "untrusted" } : {}, value)]);

/** What a card that is asked has of whoever shows it. */
export interface Asker {
  /** What holds back every press on it. */
  guard: Guard;
  /** A card is shown, now: who is signed in is read anew for it. */
  shown(): void;
  /** Its person gave `card` this answer. It takes no other before something is said of this one (`says`) or a card is shown. */
  answered(card: Card, verdict: Verdict): void;
  /** Its person set `card` aside. */
  later(card: Card): void;
  /** Its person has the device that `card` tells of removed: a change they sign for, whose card takes this one's place. It takes no other answer before something is said of that. */
  removes(card: Card): void;
}

/** The dialog a card is asked in, one card at a time. */
export class CardDialog {
  readonly dialog = el("dialog", { class: "system", tabindex: "-1", "aria-labelledby": "card-title", "aria-describedby": "card-whose card-sentence" });
  /** What the kernel says of itself while a card is asked: not the card's words, and none of an answer's. */
  readonly notice = el("div", { class: "notice", role: "status", hidden: "" });
  /** Which CYFR asks, and of which account: the kernel's own line, above whatever a card says. */
  readonly whose = el("div", { class: "whose", id: "card-whose", role: "status" });
  readonly #asker: Asker;
  #card: Card | undefined;
  /** How long the card may still be answered, where it runs out. A browser that translates the page leaves it as it is: it would write over each second, and this over that again, and the answers would move with every one. */
  readonly #time = el("span");
  /** What became of the last answer it was given. */
  #status = el("p");
  /** What the card is made of, its safe answer the first of its buttons. */
  #made: HTMLElement[] = [];
  /** How far down the card its reader is. */
  #at = 0;
  /** How often the card was shown this moment: what scrolls it now is its browser, on the way to what has the focus. */
  #settling = 0;
  #busy = false;
  /** What its person filled in to a form goes with the card. */
  #filled = false;
  /** They were told so by the last press, which was the one that says no. */
  #told = false;
  /** Whether the end of the card has been before its person. Until it has, nothing that approves is taken: the answers stay in sight while the card scrolls, and what is agreed to is read first. */
  #read = true;
  /** Says that there is more to read, in the row of the answers. */
  readonly #more = el("p", { class: "more", id: "card-more", role: "status" });

  constructor(asker: Asker) {
    this.#asker = asker;
    this.dialog.addEventListener("scroll", () => {
      if (!this.dialog.open || this.#settling) return;
      this.#at = this.dialog.scrollTop;
      this.#reads();
    });
    // Only an answer closes a card. A browser closes one all the same when Escape is pressed again, or before
    // anything else was: a card that is still asked is shown again as it closes, its approving answers waiting anew.
    this.dialog.addEventListener("cancel", (event) => event.preventDefault());
    this.dialog.addEventListener("close", () => {
      if (this.#card && !this.dialog.open) this.#show(this.#at);
    });
    trapFocus(this.dialog);
  }

  /** The card that is asked. */
  get card(): Card | undefined {
    return this.#card;
  }

  /** Asks `card`, from its beginning. `again` says that it is asked in the place of one its person signed, `aside` that it may be set aside, and `filled` that what they filled in to a form goes with it. */
  show(card: Card, { again, aside, filled }: { again: boolean; aside: boolean; filled: boolean }): void {
    this.#card = card;
    this.#busy = false;
    this.#filled = filled;
    this.#told = false;
    this.#read = false;
    this.dialog.removeAttribute("data-long");
    this.passes();

    this.#status = el("p", { class: "status", role: "status" });
    const { guard } = this.#asker;
    const offered = [...card.verdicts].sort((a, b) => Number(safe(b)) - Number(safe(a)));
    // Setting it aside answers nothing and stops no deadline: the card waits, out of the way, until it is taken up again. It is said as a no is: once the card has stood, whoever is signed in.
    const later = aside ? [guard.button("Later", () => void (this.#busy || this.#card !== card || this.#asker.later(card)), { class: "safe" }, "guard")] : [];
    // What approves waits until its person can see who is signed in. What says no does not.
    const buttons = offered.map((verdict) => guard.button(words[verdict], () => this.#answer(card, verdict), { class: safe(verdict) ? "safe" : "approve" }, safe(verdict) ? "guard" : "all"));
    // It only takes something away, and is signed for.
    if (card.device !== undefined) buttons.push(guard.button(`Remove ${quoted(card.device.name, MOST_ON_A_KEY)}`, () => this.#removes(card), { class: "safe" }, "guard"));
    const facts = drawn(card.facts.filter(({ aside }) => !aside));
    const asides = drawn(card.facts.filter(({ aside }) => aside));
    if (card.asked_at !== undefined) facts.push(el("dt", {}, card.kind === "news" ? "At" : "Asked at"), el("dd", {}, new Date(card.asked_at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })));
    this.dialog.setAttribute("class", `system ${card.kind}${card.line === "secret" ? " secret" : ""}`);
    this.#made = [
      this.whose,
      el("h2", { id: "card-title" }, card.title),
      el("p", { id: "card-sentence" }, card.sentence ?? ""),
      ...(again ? [el("p", { class: "changed", role: "status" }, CHANGED)] : []),
      el("dl", {}, ...facts),
      // How it is done and never what: nobody has to judge it, and whoever wants to can.
      ...(asides.length > 0 ? [el("details", { class: "more" }, el("summary", {}, "Details"), el("dl", {}, ...asides))] : []),
      // What would be sent is read in the card's own length, down to its end, and a line too wide for the card is broken.
      ...(card.payload ? [el("h3", {}, `The request in full${NOT_CHECKED}`), el("pre", { class: "untrusted" }, card.payload)] : []),
      ...(card.writes?.parts.length ? [this.#written(card.writes.parts)] : []),
      ...(runsOut(card) === undefined ? [] : [el("p", { class: "time", translate: "no", "data-room": OVER }, this.#time)]),
      // What is not shown of it, or not seen in what is, is the last that is read before it is answered.
      ...(card.writes?.beside ? [el("p", { class: "unseen" }, card.writes.beside)] : []),
      el("div", { class: "answers" }, this.#status, ...buttons, ...later, this.#more),
      this.notice,
    ];
    // A card longer than its window is read from its beginning.
    this.#show(0);
  }

  /** What a file is written with: its first lines, and all of it once its person asks for that, which is read to its end as any card is. It is the letters the home sent and nothing else, and no browser translates it. */
  #written(parts: Writes["parts"]): HTMLElement {
    const isNew = parts.every(({ is }) => is === "new");
    const drawn = ({ is, text }: Writes["parts"][number]) =>
      el("div", { class: is }, ...(isNew || (is !== "new" && is !== "gone") ? [] : [el("p", { class: "becomes" }, is === "new" ? "New" : "Removed")]), is === "left_out" ? el("p", {}, text) : el("pre", {}, text));
    const { first, more } = firsts(parts);
    const file = el("div", { class: isNew ? "file" : "file changes", translate: "no" }, ...first.map(drawn));
    const made = el("section", { class: "writes", "aria-labelledby": "card-writes" }, el("h3", { id: "card-writes" }, isNew ? "What is written" : "What changes"), file);
    if (more === 0) return made;
    const closed = `Show what is written (${more.toLocaleString()} more line${more === 1 ? "" : "s"})`;
    let isWhole = false;
    const { guard } = this.#asker;
    const shows = guard.button(closed, () => {
      isWhole = !isWhole;
      file.replaceChildren(...(isWhole ? parts : first).map(drawn));
      shows.textContent = isWhole ? "Show less" : closed;
      this.#read = false;
      guard.arm();
      this.#reads();
      if (!this.#read) this.dialog.setAttribute("data-long", "");
    }, { class: "shows" }, "nothing");
    made.append(shows);
    return made;
  }

  /** Nothing is asked any more, and nothing that the card said stays in the page. What the kernel says of itself is no part of it, and does. */
  shut(): void {
    this.#card = undefined;
    this.#made = [];
    this.#status = el("p");
    this.#time.textContent = "";
    if (this.dialog.open) this.dialog.close();
    this.dialog.replaceChildren(this.notice);
  }

  /** Puts an open card over what the kernel itself opened since, the one thing that ever stands over a card. Uncovered, its approving answers wait anew. */
  raise(): void {
    if (!this.dialog.open) return;
    const at = this.dialog.scrollTop;
    this.dialog.close();
    this.#show(at);
  }

  /** Says how long the card may still be answered. It is said again as time passes. */
  passes(): void {
    const deadline = this.#card && runsOut(this.#card);
    const left = deadline === undefined ? undefined : lasts(deadline);
    const says = left === undefined ? OVER : `This can be answered ${left}.`;
    if (this.#time.textContent !== says) this.#time.textContent = says;
    // A window that grew, or type that shrank, may have brought the end of the card before its person with no scrolling at all.
    if (!this.#read && this.dialog.open && !this.#settling && this.#made.length > 0) this.#reads();
  }

  /** Says what became of the last answer, and takes one again. */
  says(what: string): void {
    this.#status.textContent = what;
    this.#busy = false;
  }

  /** Says in the home's words that the card is over: it takes no answer any more, and stands until it is known how it ended. */
  ends(what: string): void {
    this.says(what);
    this.#busy = true;
    for (const button of this.dialog.querySelectorAll("button")) button.disabled = true;
    this.dialog.focus({ preventScroll: true });
  }

  /** Says what the last answer waits for, which stands meanwhile. */
  waits(what: string): void {
    this.#status.textContent = what;
  }

  /** Shows the card `at` that far down, its approving answers waiting anew and its safe answer under the focus. A browser scrolls a dialog it opens to what has the focus there, at once or a moment after, whatever it is asked: so the dialog is opened empty, the card is put in it then, and it is put where it belongs again once its browser has done that, before it is drawn. */
  #show(at: number): void {
    if (!this.dialog.open) {
      this.dialog.replaceChildren();
      this.dialog.showModal();
    }
    this.dialog.replaceChildren(...this.#made);
    this.#asker.shown();
    this.#asker.guard.arm();
    // A card with no safe answer has none of its approving ones under the focus: the dialog has it. So it has while what is typed is meant for the system's own window: the safe one would throw away what was asked for.
    const safest = this.#asker.guard.lent ? undefined : [...this.dialog.querySelectorAll("button")].find((made) => made.getAttribute("class") === "safe");
    (safest ?? this.dialog).focus({ preventScroll: true });
    const put = () => void (this.dialog.scrollTop = this.#at);
    this.#at = at;
    this.#settling++;
    put();
    this.#reads();
    // One that began longer than its window keeps a line for the word that there is more, so that nothing moves as that word goes.
    if (!this.#read) this.dialog.setAttribute("data-long", "");
    setTimeout(put, 0);
    requestAnimationFrame(() => {
      put();
      this.#settling--;
      this.#reads();
    });
  }

  /** Looks whether the end of the card is before its person now. Once it was, it has been read. */
  #reads(): void {
    const { scrollTop, clientHeight, scrollHeight } = this.dialog;
    if (scrollTop + clientHeight >= scrollHeight - 1) this.#read = true;
    this.#more.textContent = this.#read ? "" : MORE;
    if (this.#read) this.dialog.removeAttribute("data-unread");
    else this.dialog.setAttribute("data-unread", "");
    // What does not count yet says so to whoever does not see it dimmed, by the sentence over the answers.
    for (const approves of this.dialog.querySelectorAll("button")) {
      if (approves.getAttribute("class") !== "approve") continue;
      if (this.#read) for (const name of ["aria-disabled", "aria-describedby"]) approves.removeAttribute(name);
      else for (const [name, value] of [["aria-disabled", "true"], ["aria-describedby", "card-more"]] as const) approves.setAttribute(name, value);
    }
  }

  #removes(card: Card): void {
    if (this.#busy) return;
    this.#busy = true;
    this.#asker.removes(card);
  }

  #answer(card: Card, verdict: Verdict): void {
    if (this.#busy) return;
    if (!safe(verdict) && !this.#read) {
      // The press is answered by why it did not count, said anew for whoever hears the page.
      this.#more.textContent = "";
      return void setTimeout(() => this.#reads());
    }
    const isTold = this.#told;
    this.#told = verdict === "cancel";
    if (verdict === "cancel" && this.#filled && !isTold) {
      this.#status.textContent = GOES;
      return this.#asker.guard.arm();
    }
    this.#busy = true;
    this.#asker.answered(card, verdict);
  }
}
