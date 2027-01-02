// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What every page is made of: a heading, lists that are read a piece at a
// time, forms, and buttons that each do one operation. What an operation
// is called, warns of and asks for are the catalog's words.

import type { Appearance } from "./appearance.ts";
import { type Args, type Done, type Operation, words } from "./catalog.ts";
import { type Child, type View, button, el, focuses, sure } from "./dom.ts";
import type { FeedState } from "./gen/feed.ts";
import type { State } from "./gen/run.ts";
import type { ScheduleState } from "./gen/schedule.ts";
import { help } from "./help.ts";
import { type Kernel, Refused, isRefusedFor } from "./kernel.ts";
import type { Posture } from "./layout.ts";
import { endedAs, fielded } from "./lines.ts";
import type { Asks } from "./markdown.ts";
import type { People } from "./people.ts";
import type { Place } from "./places.ts";
import { why } from "./thread.ts";
import { type Choice, apart, asRead, quoted } from "../../shared/src/names.ts";

/** What a page stands on. */
export interface Ground {
  kernel: Kernel;
  people: People;
  /** How this person's Prism looks. */
  appearance: Appearance;
  /** What a link and a copy ask the kernel for. */
  asks: Asks;
  /** Goes to `place`. Where its person pressed no way there, and something stands filled in, they stay: it is said what was `done` that leads there, and the way is offered, unless whoever leads there offers it where its person looks (`offered`). */
  go(place: Place, done?: string, offered?: true): void;
  /** What its person filled in for `op` and signed for, where the home then refused it, and why: kept until it is `taken`, by being opened again or let go. */
  handed<Name extends Operation>(op: Name): { args: Args<Name>; why: string; taken(): void } | undefined;
  /** What this CYFR is called here. */
  readonly called: string;
  /** Opens the thread this person has with `person`, which begins as they first do. Where they are writing nothing there yet, `words` are there for them to send. */
  writes(person: string, words?: string): Promise<void>;
  /** Opens Security, which is the host's own. As that is done with, the keyboard is back at `way`. */
  secures(way: HTMLElement): void;
  /** Has the host ask again what its person put off, as they pressed `way`. */
  answers(way: HTMLElement): void;
  /** How the screen is held: a desk's, or one in a hand. */
  posture(): Posture;
  /** Whether the host has a bar of its own over this page, with the way to Security, as a browser's has. */
  readonly bar: boolean;
  /** What opens this home in its person's browser, where they are not in one. */
  elsewhere(): (() => void) | undefined;
}

/** What Security is called to whoever is sent there, with where it is. */
export const security = ({ bar }: Pick<Ground, "bar">): string => (bar ? "Security in the CYFR bar" : "Security in Settings");

/**
 * What is said once a host took a file to save. The desktop app answers once
 * the file is written where its person said, so it is saved. A browser host,
 * which has a bar of its own, answers as it hands the file to the browser:
 * what becomes of it there, in the browser's own window or on a full disk, no
 * page learns.
 */
export const SAVED = (bar: boolean): string => (bar ? "Check your browser’s downloads." : "Saved.");

/** What an operation does that is not undone: it is asked for twice. */
const ENDS = /\.(?:delete|remove|revoke|deny|demote|erase|decline|withdraw|forget|deactivate|empty)$/;

const failure = (error: unknown, otherwise: string): string =>
  error instanceof Refused && error.refusal.class === "confirmation_required"
    ? // The host keeps a call for as long as its card waits: one that comes back so was not signed.
      "It wasn’t signed, so nothing was done."
    : why(error, otherwise);

type Value = unknown;
export interface Field {
  /** The argument it fills in, whose word is the catalog's unless `label` says another. */
  name: string;
  kind?: "text" | "long" | "source" | "number" | "check" | "json" | "choice" | "pick";
  label?: string;
  value?: string | number | boolean;
  /** For a `choice`: the few there ever are, the first of them chosen. */
  options?: Choice[];
  /** For a `pick`: what the page found to choose from. */
  choices?: Choices;
  optional?: boolean;
  /** It names the thing that the form writes. */
  names?: true;
  /** Few need it: it is folded away under *Advanced*, unless something stands there. */
  advanced?: "folded" | "open";
  /** What it does, for whoever does not know the word. */
  about?: string;
  /** What such a thing looks like. */
  like?: string;
  /** The most characters it takes, where a person may well reach that. */
  most?: number;
  /** Its text is read to the letter: the spaces at its ends are its own, and a number is the digits that were typed. */
  exact?: boolean;
  /** What is sent where nobody touched it: a control does not show every text, nor every document, as it is. */
  was?: unknown;
  /** Told what stands there whenever that was changed, for another field that hangs on it. */
  typed?(text: string): void;
  /** Told that its person wrote there, whatever stands there then. */
  wrote?(): void;
  /** A control of its own, of several parts, in the place of one of `kind`. */
  make?(): Control;
}
/** What a person fills in, how it is read, and how it is as it was at first again. */
export interface Control {
  element: HTMLElement;
  read(): unknown;
  clear(): void;
  /** What to do where it reads as nothing for another reason than that nothing was filled in. */
  wants?(): string | undefined;
}
type Filled = Record<string, any>;

/** What a picker says of itself where a choice stands: none of its choices reads as one of these. */
const SAYS = { none: "None", choose: "Choose one", unfound: "No match", gone: "No longer in this list", reading: "Loading…", unread: "This list couldn’t be read." };
/** Reads a list to choose from: as it is, or by what says what each is called whenever that is asked. */
type Reads = () => Promise<readonly Choice[] | (() => readonly Choice[])>;

/**
 * What a person of this page can choose from, for every picker that is given
 * it, and the one place that says how that stands: it is `whole`, it is being
 * read (`reading`), or it could not be read (`unread`), and why. Something is
 * chosen from it only while it is whole. It keeps what it is read by, so that
 * it can be read once more: by whoever asks, by a press where it could not be
 * read, and by itself once its home is back.
 */
export class Choices {
  /** What there is, or what there was last while the same list is not whole. */
  now: readonly Choice[] = [];
  state: "reading" | "whole" | "unread" = "reading";
  /** Why it could not be read. */
  why = "";
  readonly none: string;
  readonly #shown: ((isAnother: boolean) => void)[] = [];
  /** What each is called by now, of the list there is. */
  #words: () => readonly Choice[] = () => [];
  #reads: Reads | undefined;
  #reading = 0;
  /** Whether it is of people. One is chosen only from a list that is whole and has them; anything else that a page began with stays what it is. */
  readonly isOfPeople: boolean;
  /** Whether the one there is, where there is no other, is chosen without its person choosing it. */
  readonly takesOnly: boolean;

  /** `none` is said where there is nothing to choose. */
  constructor(none: string, { ofPeople = false, takesOnly = false } = {}) {
    this.none = none;
    this.isOfPeople = ofPeople;
    this.takesOnly = takesOnly;
  }

  /** Has what `reads` comes to be what there is to choose from. It is another list than the one there was, and none is chosen of it yet. */
  offer(reads: Reads): Promise<void> {
    this.now = [];
    return this.#read(reads, true);
  }

  /** Reads the same list once more. What was chosen stays, and is held to the list once that is whole. */
  again(reads = this.#reads): Promise<void> {
    return reads ? this.#read(reads, false) : Promise.resolve();
  }

  async #read(reads: Reads, isAnother: boolean): Promise<void> {
    const mine = ++this.#reading;
    this.#reads = reads;
    this.#tell("reading", "", isAnother);
    try {
      const now = await reads();
      if (mine !== this.#reading) return;
      this.#words = typeof now === "function" ? now : () => now;
    } catch (error) {
      if (mine === this.#reading) this.#tell("unread", why(error, ""));
      return;
    }
    this.#says();
  }

  /** It cannot be read now, for `why`: a reading that goes on comes to nothing. */
  lost(why: string): void {
    this.#reading++;
    this.#tell("unread", why);
  }

  /** Calls each what it is called by now, of the same list, and reads one that could not be read. What was chosen stays chosen. */
  anew(): void {
    if (this.state === "whole") this.#says();
    else if (this.state === "unread") void this.again();
  }

  #says(): void {
    this.now = apart(this.#words(), Object.values(SAYS));
    this.#tell("whole", "");
  }

  /** `show` is told of each change, and whether it is another list than the one there was. */
  watch(show: (isAnother: boolean) => void): void {
    this.#shown.push(show);
  }

  #tell(state: Choices["state"], why: string, isAnother = false): void {
    Object.assign(this, { state, why });
    for (const show of this.#shown) show(isAnother);
  }

  /** What stands in the way of choosing one of `chosen` from it, or nothing. */
  wants(chosen: readonly string[]): string | undefined {
    if (!this.isOfPeople || chosen.length === 0) return undefined;
    if (this.state === "reading") return "The list of people is still loading. Try again in a moment.";
    if (this.state === "unread") return "The list of people couldn’t be read. Press Try again first.";
    return chosen.every((of) => this.now.some(([value]) => value === of)) ? undefined : "gone";
  }
}

/** What is there where a form writes, and the revision it is of. */
export interface There {
  revision: number;
  /** The thing itself, for whoever makes the call of what was filled in. */
  is?: unknown;
  /** What its person is shown before it is written over: a sentence, the thing itself, and what writing over it is called. None where nothing is there. With no `send` it is not written over from here. */
  now?: { says: string; shown: Node[]; send?: string };
}
/** How a form looks at what is there. */
export interface Over {
  /** `anew` has it looked at once more, where what is shown of it turned out to be of another or gone. It resolves to whether that was still shown: what was asked about since is left as it is. */
  there(filled: Filled, anew: () => Promise<boolean>): Promise<There>;
  /** It makes what is not there yet, and its home does not tell the two apart: it looks before it is sent. */
  looksFirst?: true;
  /** What to do about a refusal, by its reason, where the page can say more of it than the home. */
  refused?(reason: string): string | undefined;
}
/** What every form is called, and those in which something stands filled in that was not sent: since its person typed or chose something there, or what was handed back was put there, until it is sent or cancelled. Folded or open is the same: what is in it is there. */
const titles = new WeakMap<Element, string>();
const begun = new WeakSet<Element>();
/** Whether something stands filled in in `form`. */
export const isBegun = (form: Element): boolean => begun.has(form);
/** What was put into `form` for its person is theirs as what they typed there. */
export const fillsIn = (form: Element): void => void begun.add(form);
/** What the first form is called that stands filled in within `within`, itself among them and none that is `but` one to count, or nothing. The one place that says so, for what would take a form's place inside a page and for leaving the page alike. */
export function filledIn(within: Element | null | undefined, but: (form: Element) => boolean = () => false): string | undefined {
  if (!within?.isConnected) return undefined;
  const form = [within, ...within.querySelectorAll("details")].find((one) => begun.has(one) && !but(one));
  return form && titles.get(form);
}
/** The forms whose page keeps what stands in them as it is left, and has it stand there again. */
const kept = new WeakSet<Element>();
/** What is typed in `form` is kept by its page as that is left: nothing of it goes with the page. */
export const staysTyped = (form: Element): void => void kept.add(form);
/** What the first form is called that stands filled in within `within` and goes with its page as that is left, or nothing. */
export const goesWith = (within: Element): string | undefined => filledIn(within, (form) => kept.has(form));
/** That the form called `title` holds what nobody sent. */
export const unsent = (title: string): string => `${title} is filled in and not sent.`;
/** Why nothing takes the place of what stands in `within`: a form there, other than `but`, is filled in, which is its person's to send or to cancel first. */
export const unleft = (within: Element | null | undefined, but?: Element): string | undefined => {
  const title = filledIn(within, (form) => form === but);
  return title === undefined ? undefined : `${unsent(title)} Send it or press Cancel first.`;
};
/** What whoever leaves a page is told where a form on it is filled in and goes with it: the press that is said of is the first, and a second one leaves. */
export const discards = (title: string): string => `${unsent(title)} Press again to discard it.`;

/** A form, which its page may send as its person does. `before` is said beside what comes of that. */
export type Form = HTMLElement & { send(before?: string): Promise<void>; /** Whoever put it there is told that it was cancelled, and not only folded. */ cancelled?: () => void };
/** What a form may need beside what it asks for. */
export interface More<Name extends Operation> {
  /** What it does it to, as the home names that, where there may be such a form for each of several: of the fields that name it, where they do. */
  of?(filled: Filled): string;
  /** What sending is called, where that is not the form's title. */
  send?: string;
  over?: Over;
  /** It makes something new under a name of the page's own making: where the home answers that the name was taken meanwhile, what is asked is made once more and sent again, and nobody is told. */
  named?: true;
  /** How it ended, for whoever closed the form before it was answered: what an answer means is the caller's to say. */
  ended?(done: Done<Name>): string;
}

/** How often a form that names what it makes tries another name. */
const NAMES = 8;

/** What was sent from a home's pages, by what it does and to what. It is of the thing it is for: a form that is closed or made anew, and any other for the same, finds it here. */
interface Sent {
  /** Not answered yet, with what tells each form that waits for it. It is let go of as the answer comes. */
  waiting: Map<string, Set<() => Told>>;
  /** How the last ones ended that nobody read yet, and no more of them. */
  ended: Map<string, string>;
}
/** Of a form that was told: what it is for, and whether it is on the screen and is read there. */
interface Told {
  key: string;
  isShown: boolean;
  isRead: boolean;
}
const sends = new WeakMap<Kernel, Sent>();
/** How many endings are kept for whoever comes back. */
const ENDINGS = 50;

const CHANGED = "This changed elsewhere since you opened it. Nothing was saved, and what you filled in is still here.";
const GONE = "This is gone. Nothing was saved, and what you filled in is still here.";
const OPEN_AGAIN = "Open the page again to see it now.";
/** Which revision a thing is at, where an answer says that it is another than was seen and that nothing was done. */
const changed = (answer: object) => ("changed" in answer ? (answer.changed as { revision: number }) : undefined);

/** A list on a page, which can be read again. */
export interface Listing {
  element: HTMLElement;
  again(): Promise<void>;
}

/** A place on a page for what is chosen there. */
export interface Detail {
  element: HTMLElement;
  /** Something is chosen, `of` a thing where it goes with that: what says how it is shown, and why it could not be. A form that is shown takes all of it with it as it is cancelled. */
  chooses(of?: string): { shows(...what: Node[]): void; says(sentence: string): void };
  /** The thing `of` is there no more: what stands there of it goes, and what still comes for it is not shown. What is of another stays. */
  ended(of: string): void;
}

export class Page implements View {
  readonly element: HTMLElement;
  readonly ground: Ground;
  /** It shows more of the home than what it lists, and that is read only as the page is opened. */
  shows = false;
  /** Each change here is made to all that was read, and what is read anew takes the place of every form: none is made while another form stands filled in, which is said. */
  whole = false;
  /** Goes on with the program of this name, which its person signed for here before the page was loaded anew. */
  added?: (program: string) => void;
  /** Is told of each refusal of what this page asks for, first: one it takes up is said nowhere else. */
  refused?: (why: Refused) => boolean;
  readonly #actions = el("div", { class: "page-actions", hidden: "" });
  readonly #help = el("div", { class: "page-help", hidden: "" });
  readonly #body = el("div", { class: "body" });
  /** Where the page says, before anything else of its own, that a change was signed for and not made. */
  readonly #handed = el("div", { class: "handed", role: "status", hidden: "" });
  /** What looks whether a call was handed back, for each this page says it of. */
  readonly #hands: (() => void)[] = [];
  /** The lists that were ever made for this page. */
  readonly #lists: { element: HTMLElement; anew(): unknown }[] = [];
  /** What else of it is read, besides its lists. */
  readonly #others: (() => unknown)[] = [];
  /** Which opening of what was handed back is waited for: the last one, until the line is gone. */
  readonly #opening = turns();
  readonly #trouble = el("p", { class: "trouble", role: "alert" });
  readonly #feedback = el("p", { class: "feedback", role: "status" });

  /** `helps` says what to do there first, on a page that does not say it by itself. */
  constructor(ground: Ground, title: string, sentence = "", helps?: string) {
    this.ground = ground;
    this.element = el("section", { class: "sheet" },
      el("header", { class: "page-head" },
        el("div", { class: "page-title" }, el("h1", {}, title), this.#help, sentence !== "" && el("p", { class: "quiet" }, sentence)),
        this.#actions,
      ),
      this.#handed,
      this.#trouble,
      this.#feedback,
      this.#body,
    );
    this.helps(helps);
  }

  /** Says behind the mark at the title what to do here first, or has none there. */
  helps(says: string | undefined): void {
    this.#help.hidden = says === undefined;
    this.#help.replaceChildren(...(says === undefined ? [] : [help(this.ground, says)]));
  }

  add(...parts: Child[]): this {
    this.#body.append(...parts.filter((part) => part !== undefined && part !== false));
    return this;
  }

  actions(...parts: Child[]): this {
    this.#actions.append(...parts.filter((part) => part !== undefined && part !== false));
    this.#actions.hidden = this.#actions.children.length === 0;
    return this;
  }

  /** Says why something its person pressed for was not done, in sight wherever on the page they pressed. */
  say(sentence: string): void {
    this.notes(sentence);
    if (sentence !== "") this.#trouble.scrollIntoView?.({ block: "nearest" });
  }

  /** Says why something was not done that the page did by itself. Its person may be reading anywhere on it, and is moved nowhere. */
  notes(sentence: string): void {
    this.#feedback.textContent = "";
    this.#trouble.textContent = sentence;
  }

  /** Acknowledges what its person did, in the page's quiet status area and in sight wherever on the page they pressed. */
  feedback(sentence: string): void {
    this.#trouble.textContent = "";
    this.#feedback.textContent = sentence;
    if (sentence !== "") this.#feedback.scrollIntoView?.({ block: "nearest" });
  }


  /** Says that the host asks its person to sign for what they filled in, for as long as it does: what came of it is said there. */
  signs(): void {
    const sentence = "This CYFR asks you to sign for this. It is done once you do.";
    const isAsked = this.ground.kernel.asksNow(() => void (this.#feedback.textContent === sentence && this.feedback("")));
    if (isAsked) this.feedback(sentence);
  }

  /** Acknowledges what its person asked for and is there now, with the way `on` to it, in sight as any other. */
  arrived(sentence: string, on: HTMLElement): void {
    this.feedback("");
    this.#feedback.replaceChildren(`${sentence} `, on);
    this.#feedback.scrollIntoView?.({ block: "nearest" });
  }

  /** Does something, and says why where it was not done. Resolves to what came of it, or nothing. */
  async does<Made>(run: () => Promise<Made>, otherwise = "That couldn’t be done.", say = (sentence: string) => this.say(sentence)): Promise<Made | undefined> {
    this.#feedback.textContent = "";
    say("");
    try {
      return await run();
    } catch (error) {
      if (!(error instanceof Refused && this.refused?.(error))) say(failure(error, otherwise));
      return undefined;
    }
  }

  /** Reads what the page shows by itself, and says why where it could not: nobody pressed for it, and nobody is moved to that. */
  reads<Made>(run: () => Promise<Made>, otherwise?: string): Promise<Made | undefined> {
    return this.does(run, otherwise, (sentence) => this.notes(sentence));
  }

  /**
   * Says at the very top of the page that a call of `op` its person signed for was not made, and why, as the page opens
   * or while it is open. `what` is what the call was to change. It opens nothing by itself and moves nothing: `opens` is
   * what "Open it again" does, and resolves to why it could not just now, which is said here, or to nothing once the form
   * stands open. Then, and where its person lets it go, it is taken. What it reads may come once nobody waits for it any
   * more: from then on it `isWanted` no longer, and `opens` leaves the page as it is.
   */
  hands<Name extends Operation>(op: Name, what: (args: Args<Name>) => string, opens: (args: Args<Name>, isWanted: () => boolean) => Promise<string | undefined>): void {
    const looks = (): void => {
      const back = this.ground.handed(op);
      if (back) this.#tells(what(back.args), back.why, (isWanted) => opens(back.args, isWanted), back.taken);
    };
    this.#hands.push(looks);
    looks();
  }
  handed(): void {
    this.#unsays();
    for (const looks of this.#hands) looks();
  }
  /** Takes the line away, and ends an opening that goes on. */
  #unsays(): void {
    this.#opening();
    this.#handed.replaceChildren();
    this.#handed.hidden = true;
  }
  #tells(what: string, why: string, open: (isWanted: () => boolean) => Promise<string | undefined>, taken: () => void): void {
    const said = el("p", {});
    const ends = (): void => {
      this.#unsays();
      taken();
    };
    const again = button("Open it again", async () => {
      said.textContent = "";
      const isMine = this.#opening();
      // Whoever left the page finds the line there as they come back.
      const isWanted = () => isMine() && this.element.isConnected;
      const unopened = await open(isWanted).catch((error: unknown) => failure(error, "It couldn’t be read just now."));
      if (!isWanted()) return;
      if (unopened === undefined) ends();
      else said.textContent = unopened;
    });
    this.#handed.replaceChildren(el("p", { class: "trouble" }, `Your change to ${what} wasn’t made${why === "" ? "." : `: ${why}`}`), el("div", { class: "acts" }, again, button("Discard", ends)), said);
    this.#handed.hidden = false;
  }

  /**
   * Has `form` stand open and brings it into view, as its person asked. `sent` is what they sent before, where the form
   * is not filled in with it: it stands above as text, to take over by hand, until the form is closed.
   */
  again(form: Form, sent?: { why: string; was: HTMLElement }): Form {
    form.setAttribute("open", "");
    if (sent) {
      const says = el("div", { class: "handed", role: "status" }, el("p", {}, `${sent.why} The form is empty. This is what you sent:`), sent.was);
      (form.querySelector(".form-panel") ?? form).prepend(says);
      form.addEventListener("toggle", () => void ((form as unknown as HTMLDetailsElement).open || says.remove()));
    }
    queueMicrotask(() => form.scrollIntoView?.({ block: "nearest" }));
    return form;
  }

  /** A button that does `op`, and then what follows from what it answered. What ends something asks once more first, and so does whatever is told what `comes` of it. */
  act<Name extends Operation>(op: Name, args: Args<Name>, then: (done: Done<Name>) => unknown = () => {}, label = words(op).title, comes = ENDS.test(op) ? words(op).sentence : undefined): HTMLButtonElement {
    const run = async () => {
      const filled = this.whole ? unleft(this.element) : undefined;
      if (filled !== undefined) return void this.say(filled);
      made.disabled = true;
      const answer = await this.does(() => this.ground.kernel.call(op, args));
      made.disabled = false;
      if (answer === undefined) return;
      if (changed(answer)) this.say(`This changed elsewhere, so nothing was done. ${OPEN_AGAIN}`);
      else then(answer as Done<Name>);
    };
    const made = comes !== undefined || ENDS.test(op) ? sure(label, run, { comes }) : button(label, run);
    return made;
  }

  /**
   * A button that does `op`, which removes something as its row shows it, asked for once more first. What is another by now stays, which the home says
   * by refusing it as `another`. `then` is told whether it is gone or is another, for the row to be read again.
   */
  removes<Name extends Operation>(op: Name, args: Args<Name>, another: string, then: (isGone: boolean) => unknown): HTMLButtonElement {
    const { title, sentence } = words(op);
    const made = sure(title, async () => {
      made.disabled = true;
      let isAnother = false;
      const gone = await this.does(() => this.ground.kernel.call(op, args).catch((error: unknown) => {
        isAnother = isRefusedFor(error, another);
        throw error;
      }));
      made.disabled = false;
      if (gone || isAnother) await then(!isAnother);
    }, { comes: sentence });
    return made;
  }

  /**
   * A form for `op`, folded away until it is wanted. `args` makes the call of
   * what was filled in, or says why nothing is sent, and `sentence` is said
   * before it is sent.
   *
   * It is one attempt at a time. While it waits it is neither filled in nor
   * sent again. However it is closed, the attempt is over: nothing may be
   * written over any more, and an answer that comes later touches neither
   * what is filled in nor the page. Until it comes no form for the same
   * sends anything more, and the one that is there then says how it ended. Where the home answers that the thing was
   * changed elsewhere, that is said at once, and what was filled in stays.
   * `over` then finds what is there: only once its person was shown that is
   * it written over, and `args` is given the very revision they were shown,
   * and what was shown (`There.is`): never what a later look found.
   */
  form<Name extends Operation>(
    op: Name,
    fields: Field[],
    args: (filled: Filled, over?: number, is?: any) => Args<Name> | Promise<Args<Name>>,
    then: (done: Done<Name>) => unknown = () => {},
    title = words(op).title,
    sentence = words(op).sentence,
    { of = () => "", send: label = title, over, named, ended = () => "Done." }: More<Name> = {},
  ): Form {
    const { labels } = words(op);
    const made = fields.map((field) => {
      const label = field.label ?? labels[field.name] ?? field.name;
      return { field, label, ...control(field, label) };
    });
    const trouble = el("p", { class: "trouble", role: "alert" });
    const current = el("div", { hidden: "" });
    /** How what was sent for the same before stands. */
    const late = el("p", { class: "feedback", role: "status" });
    const { kernel } = this.ground;
    const sent: Sent = sends.get(kernel) ?? { waiting: new Map(), ended: new Map() };
    sends.set(kernel, sent);
    const keyOf = (filled: Filled) => `${op} ${of(filled)}`;
    /** What names the thing by now, as far as it is filled in. */
    const now = (): Filled => Object.fromEntries(made.filter(({ field }) => field.names).map(({ field, read }) => [field.name, read()]).filter(([, value]) => value !== undefined));
    let attempt = 0;
    /** An attempt of this form's own is going on, and it was not closed since. */
    let isLive = false;
    /** What the last thing said in `late` is of, and whether that is that it waits. */
    let saidOf = "";
    let saysWaiting = false;
    /** Shows what is under way for what this form is for by now, or how it ended. */
    const tell = (): Told => {
      const key = keyOf(now());
      const [waiting, ended] = [sent.waiting.get(key), sent.ended.get(key)];
      waiting?.add(tell);
      send.disabled = isLive || waiting !== undefined;
      // How it ended stays until this form is sent again, closed or for something else. That it waits is over once it does not.
      if (isLive || saidOf !== key || saysWaiting) late.textContent = "";
      saysWaiting = !isLive && waiting !== undefined;
      if (saysWaiting) late.textContent = "The last one you sent isn’t answered yet. Send again once it is.";
      else if (!isLive && ended !== undefined) late.textContent = `The last one you sent: ${ended}`;
      saidOf = key;
      return { key, isShown: folded.isConnected, isRead: folded.open && folded.isConnected };
    };
    let shown: There | undefined;
    /** What is asked about, or nothing any more: another name, another look, or a form that was closed ends it. */
    let asked: There | undefined;
    /** Says what stands in the way, or nothing. Only with what is there on the screen may it be written over. */
    const stands = (says = "", there?: There) => {
      asked = there;
      shown = there?.now?.send === undefined ? undefined : there;
      trouble.textContent = says;
      send.textContent = there?.now?.send ?? label;
      current.replaceChildren(...(there?.now?.shown ?? []));
      current.hidden = current.children.length === 0;
    };
    const look = async (filled: Filled, over: Over): Promise<There> => {
      const found: There = await over.there(filled, async () => {
        if (asked !== found) return false;
        const now = await look(filled, over).catch(() => undefined);
        if (asked !== found) return false;
        stands(now?.now?.says ?? (now ? GONE : CHANGED), now);
        return true;
      });
      return found;
    };
    const run = async (before?: string) => {
      const mine = ++attempt;
      const isOver = () => attempt !== mine || !folded.open || !folded.isConnected;
      isLive = filling.inert = true;
      tell();
      let sending: string | undefined;
      /** It is answered: with `how` it ended where nobody was there to be shown it. */
      const answered = (how?: string) => {
        if (sending === undefined) return;
        const [key, tells] = [sending, sent.waiting.get(sending) ?? []];
        sending = undefined;
        sent.waiting.delete(key);
        if (how !== undefined) sent.ended.set(key, how);
        const told = [...tells].map((tell) => tell()).filter((one) => one.key === key);
        // Once it was read it is said by no form after these.
        if (told.some(({ isRead }) => isRead)) sent.ended.delete(key);
        for (const oldest of sent.ended.keys()) if (sent.ended.size > ENDINGS) sent.ended.delete(oldest);
        // Another form took the place of this one, and none is there for the same: the page says it.
        if (how !== undefined && !told.some(({ isShown }) => isShown)) this.feedback(`${title}: ${how}`);
      };
      const filled: Filled = {};
      const done = await this.does(async () => {
        const other = this.whole ? unleft(this.element, folded) : undefined;
        if (other !== undefined) throw new Missing(other);
        for (const { field, label, read, wants } of made) {
          const value = read();
          const wanted = wants?.();
          // What is said of it is of something that is in sight.
          if (field.advanced) more.open ||= wanted !== undefined || (value === undefined && !field.optional);
          if (wanted !== undefined) throw new Missing(wanted);
          if (value === undefined && !field.optional) throw new Missing(`${label} is missing or can’t be read.`);
          if (value !== undefined) filled[field.name] = value;
        }
        const key = keyOf(filled);
        let seen = shown;
        if (seen === undefined && over?.looksFirst) {
          const there = await look(filled, over);
          if (isOver()) return undefined;
          if (there.now) return stands(there.now.says, there);
          stands();
          seen = there;
        }
        if (before !== undefined) {
          current.replaceChildren(el("p", { class: "feedback", role: "status" }, before));
          current.hidden = false;
        }
        const asking = args(filled, seen?.revision, seen?.is);
        // Sent as it is pressed, unless something is looked at first.
        const call = asking instanceof Promise ? await asking : asking;
        if (isOver()) return undefined;
        // Asked as it is sent: another form for the same may have sent one while this one looked.
        if (sent.waiting.has(key)) return undefined;
        sent.ended.delete(key);
        sent.waiting.set((sending = key), new Set([tell]));
        const asks = (call: Args<Name>) =>
          kernel.call(op, call).catch((error: unknown) => {
            const says = error instanceof Refused ? over?.refused?.(error.refusal.reason) : undefined;
            throw says === undefined ? error : new Missing(says);
          });
        let answer = await asks(call);
        for (let tries = 0; named && tries < NAMES && changed(answer) !== undefined && !isOver(); tries++) answer = await asks(await args(filled, seen?.revision, seen?.is));
        const isChanged = changed(answer) !== undefined;
        if (isOver()) return answered(isChanged ? "It changed elsewhere first, so nothing was done." : ended(answer as Done<Name>));
        answered();
        if (!isChanged) return answer as Done<Name>;
        stands(over ? CHANGED : `${CHANGED} ${OPEN_AGAIN}`);
        const there = over && (await look(filled, over).catch(() => undefined));
        if (isOver()) return undefined;
        if (there?.now) stands(there.now.says, there);
        else if (over && !there) stands(`${CHANGED} It couldn’t be read as it is now. Send again to retry.`);
        return undefined;
      }, undefined, (sentence) => {
        if (isOver()) return answered(sentence);
        answered();
        trouble.textContent = sentence;
      });
      if (attempt === mine) isLive = filling.inert = false;
      tell();
      if (isOver() || done === undefined) return;
      close();
      for (const { clear } of made) clear();
      begun.delete(folded);
      then(done);
    };
    const send = button(label, () => run(), { class: "send" });
    const summary = el("summary", {}, title);
    const ends = () => {
      attempt++;
      isLive = filling.inert = false;
      stands();
      late.textContent = "";
      tell();
    };
    const close = () => {
      ends();
      folded.open = false;
      focuses(summary);
    };
    const cancels = () => {
      close();
      begun.delete(folded);
      itself.cancelled?.();
    };
    // No form element: a sandboxed page submits none.
    const shows = ({ field, label, element }: (typeof made)[number]) => {
      const about = field.about !== undefined && el("small", {}, field.about);
      return field.make ? el("fieldset", {}, el("legend", {}, label), about, element) : el("label", {}, el("span", {}, label), about, element);
    };
    const [few, most] = [true, false].map((isFew) => made.filter(({ field }) => (field.advanced !== undefined) === isFew)) as [typeof made, typeof made];
    const more = el("details", { class: "advanced", ...(few.some(({ field }) => field.advanced === "open") && { open: "" }) }, el("summary", {}, "Advanced"), ...few.map(shows));
    const filling = el("div", { class: "filling" }, ...most.map(shows), few.length > 0 && more);
    const folded = el(
      "details",
      { class: "form" },
      summary,
      el("div", { class: "form-panel" },
        sentence !== undefined && el("p", { class: "quiet" }, sentence),
        filling,
        trouble,
        current,
        late,
        el("div", { class: "form-actions" }, button("Cancel", cancels), send),
      ),
    );
    // What its person fills in is theirs until it is sent or cancelled (`unleft`).
    titles.set(folded, title);
    for (const typed of ["input", "change"]) filling.addEventListener(typed, () => void begun.add(folded));
    // What was shown is of the thing that was named: another name is another thing.
    for (const { field, element } of made) {
      if (!field.names) continue;
      element.addEventListener("input", () => {
        if (asked) stands();
        tell();
      });
    }
    // A browser says that it closed only later, and says nothing where it was opened again by then: the press that closes it ends the attempt.
    summary.addEventListener("click", () => folded.open && ends());
    folded.addEventListener("toggle", () => {
      if (!folded.open) return ends();
      // How the last one ended is read here, and is said by no form after this one.
      sent.ended.delete(tell().key);
    });
    folded.addEventListener("keydown", (event) => {
      if (event.key !== "Escape" || !folded.open) return;
      event.stopPropagation();
      close();
    });
    tell();
    const itself: Form = Object.assign(folded, { send: run });
    return itself;
  }

  /** A place for what is chosen of a list. What still comes for what was chosen before is neither shown nor said, and nothing takes the place of a form there that stands filled in (`unleft`). */
  detail(): Detail {
    const element = el("div", { class: "setting-detail" });
    const turn = turns();
    /** What was asked for last, and what stands there: another may be asked for and not come. */
    let [asked, shown]: (string | undefined)[] = [];
    const empties = () => {
      element.replaceChildren();
      shown = undefined;
    };
    const chooses = (of?: string) => {
      asked = of;
      const isMine = turn();
      const from = document.activeElement;
      return {
        shows: (...what: Node[]) => {
          if (!isMine()) return;
          // What stands filled in there stays until its person sends or closes it, whatever else they asked for.
          const filled = what.length > 0 ? unleft(element) : undefined;
          if (filled) return void this.say(filled);
          element.replaceChildren(...what);
          shown = what.length > 0 ? of : undefined;
          for (const form of what) if ("send" in form) untilCancelled(form as Form, from, empties);
        },
        says: (sentence: string) => void (isMine() && this.say(sentence)),
      };
    };
    const ended = (of: string) => {
      if (asked === of) turn();
      if (shown === of) empties();
    };
    return { element, chooses, ended };
  }

  anew(): boolean {
    const there = this.#lists.filter(({ element }) => element.isConnected);
    for (const { anew } of there) void anew();
    for (const anew of this.#others) void anew();
    return there.length > 0 && !this.shows;
  }
  /** Has `anew` read what else the page shows, whenever its lists are read anew. */
  also(anew: () => unknown): void {
    this.#others.push(anew);
  }

  /**
   * A list whose rows may ask for it to be read again. `load` reads a piece at a time, each from the `next` of the one before; one that is `anew` is of another list than the pieces before it, and stands in their place.
   * Where two of its things may have one name, `named` says the key and the name of each, and a row is made with what its thing is called among them (`Rows`).
   * `none` is said where there is nothing of the list there is by then: a sentence, or on a page that holds nothing yet what it says of that (`nothingYet`).
   * Whoever turned to a row since it was asked for keeps it until they leave it: only then what was read takes its place, which `shown` is told of.
   * `holds` is told of all there is of it as it was read, before that and however it is drawn: of nothing, where the whole of it could not be read.
   * What it `says` stands below the items, or for them where there are none, for as long as a look later may find it otherwise. Retry then does what it `asks` first. Where reading failed it reads that piece again, and does nothing else.
   */
  list<Item>(load: (next?: string) => Promise<{ items: Item[]; next?: string | undefined; anew?: boolean; says?: string | undefined; asks?: (() => Promise<unknown>) | undefined; shown?: () => void }>, row: (item: Item, again: () => unknown, name: string) => HTMLElement, none: string | (() => string | HTMLElement), named?: (item: Item) => Choice, holds?: (items: readonly Item[]) => void): Listing {
    const empty = (sentence: string, state = "empty") => el("p", { class: state, role: "status" }, sentence);
    const rows = el("div", { class: "rows" }, empty("Loading…", "loading"));
    const there = new Rows<Item>(rows, (item, name) => row(item, () => read(), name), named);
    const more = button("More", () => read(from), { class: "more" });
    const retry = button("Retry", () => read(failed, asks), { class: "retry", hidden: "" });
    more.hidden = true;
    let from: string | undefined;
    /** What was read as it failed, or nothing for the whole. */
    let failed: string | undefined;
    let asks: (() => Promise<unknown>) | undefined;
    /** All there is of it, as it was read. */
    let held: readonly Item[] = [];
    /** Which reading is the last one that was asked for: an older one's answer is dropped. */
    let reading = 0;
    /** `at` is where the focus was as it was asked for: nowhere, where nobody asked. */
    const read = async (next?: string, before?: () => Promise<unknown>, at: Element | null = document.activeElement) => {
      const mine = ++reading;
      let waits = false;
      /** Has `draw` stand in the place of all the rows. */
      const replaces = (draw: () => void) => {
        waits = true;
        // What a page says that holds nothing yet is no row that somebody turned to. Whoever pressed its button is on the page then, where the button is gone.
        const isBare = () => rows.querySelector(".nothing-yet") !== null;
        onceFree(() => mine === reading && !isBare() && isAt(rows, at), () => {
          if (mine !== reading) return;
          const isGoing = isBare() && isAt(rows);
          draw();
          if (isGoing) focuses(rows.closest<HTMLElement>(".page"), { preventScroll: true });
          waits = false;
          more.disabled = retry.disabled = false;
        });
      };
      let asked = !before;
      message.textContent = before ? "Loading…" : "";
      more.disabled = retry.disabled = true;
      rows.setAttribute("aria-busy", "true");
      try {
        if (before) {
          await before();
          asked = true;
          if (mine !== reading) return;
        }
        const page = await load(next);
        if (mine !== reading) return;
        const isAnew = next === undefined || page.anew;
        holds?.((held = isAnew ? page.items : [...held, ...page.items]));
        const draw = () => {
          if (isAnew) there.set(page.items);
          else there.add(page.items);
          if (rows.children.length === 0 && page.says === undefined) {
            const said = typeof none === "string" ? none : none();
            rows.append(typeof said === "string" ? empty(said) : said);
          }
          from = page.next;
          failed = undefined;
          asks = page.asks;
          message.textContent = page.says ?? "";
          retry.hidden = page.says === undefined;
          more.hidden = from === undefined;
          page.shown?.();
        };
        if (isAnew) replaces(draw);
        else draw();
      } catch (error) {
        if (mine !== reading) return;
        if (error instanceof Refused && this.refused?.(error)) return;
        failed = next;
        if (asked) asks = undefined;
        retry.hidden = false;
        message.textContent = failure(error, "This list couldn’t be read.");
        more.hidden = true;
        if (next !== undefined) return;
        holds?.((held = []));
        replaces(() => rows.replaceChildren());
      } finally {
        if (mine === reading) {
          rows.setAttribute("aria-busy", "false");
          more.disabled = retry.disabled = waits;
        }
      }
    };
    const message = el("span", { role: "status" });
    const actions = el("div", { class: "list-actions" }, el("div", { class: "list-error" }, message, retry), more);
    const made = { element: el("div", { class: "listing" }, rows, actions), again: () => read() };
    this.#lists.push({ element: made.element, anew: () => read(undefined, undefined, null) });
    void read();
    return made;
  }
}

/** What was not filled in, said as a refusal would be. */
export class Missing extends Refused {
  constructor(message: string) {
    super({ class: "invalid_argument", reason: "missing", message, stage: "surface" });
  }
}

/** Whether its person is at something in `element`, and came there since the focus was at `from`. */
export function isAt(element: HTMLElement, from: Element | null = null): boolean {
  const at = document.activeElement;
  return at !== null && at !== document.body && at !== from && element.contains(at);
}
/** How often it is looked whether somebody let go of what they were at. */
const LOOKS_MS = 250;
/**
 * Draws what an answer brought once nothing there `isHeld`: at once, or as soon as its person lets go of it. An answer comes late, and what somebody
 * opened, typed or turned to since it was asked for is theirs: it is looked for as the page is drawn, and not only as it is read.
 */
export function onceFree(isHeld: () => boolean, draw: () => void): void {
  if (isHeld()) setTimeout(() => onceFree(isHeld, draw), LOOKS_MS);
  else draw();
}

/** Turns at one place of a page. Whoever takes one is told, as often as it asks, whether nobody has taken another since: what comes late of an earlier one changes nothing there. */
export function turns(): () => () => boolean {
  let last = 0;
  return () => {
    const mine = ++last;
    return () => mine === last;
  };
}

/** Has the kernel ask for something in a form of its own, and reads the page again once it is done. */
export const asks = ({ kernel }: Ground, page: Page, label: string, act: "secret_form" | "pair_form" | "share_form", then: Listing) =>
  button(label, () => fills(page, () => kernel.form(act), () => then.again()), { class: "primary" });

/** Has the kernel's own form that `opens` filled in, says where it waits for a signature, and goes on with `then` once it is done. Resolves to how it ended. */
export async function fills(page: Page, opens: () => ReturnType<Kernel["form"]>, then: () => unknown): Promise<Awaited<ReturnType<Kernel["form"]>>["state"] | undefined> {
  const filled = await page.does(opens);
  if (filled?.state === "signing") page.signs();
  if (filled?.state === "done") await then();
  return filled?.state;
}

/**
 * Has `form` be there until it is cancelled, where something else than itself opened it: left as it was, it would only be a
 * second way to that. `empties` takes it away, and whoever cancelled it is back at what they opened it `from`. One that is
 * folded stays, with all that was typed in it.
 */
export function untilCancelled(form: Form, from: Element | null, empties: () => void): void {
  form.cancelled = () => {
    empties();
    if (from?.isConnected) focuses(from as HTMLElement);
  };
}

/** One thing in a list: what it is, how it stands, and what can be done with it. How it stands is laid out under what it is, so it stands in a `div`: a screen reader on Linux is told nothing of a `span` that is laid out as a block (`test/untold.mjs`). */
export function row(what: Child, stands: Child, ...acts: Child[]): HTMLElement {
  return el("div", { class: "row" },
    el("div", { class: "what" }, el("strong", {}, what), !!stands && el("div", { class: "quiet row-meta" }, stands)),
    acts.some((act) => act !== undefined && act !== false) && el("div", { class: "acts" }, ...acts),
  );
}

/** The first button in the row of what is called `title`, in `within`. */
export const inRow = (within: HTMLElement, title: string): HTMLElement | undefined => [...within.querySelectorAll(".row")].find((row) => row.querySelector("strong")?.textContent === title)?.querySelector("button") ?? undefined;

/**
 * The rows of a list that grows, in `into`. Each is made by `make` with what its
 * thing is called among all of them (`apart`), of the key and the name that
 * `named` says of it. One that is called something else once more are there is
 * made anew. Without `named` no two of the list can have one name.
 */
export class Rows<Item> {
  readonly #into: HTMLElement;
  readonly #make: (item: Item, name: string) => HTMLElement;
  readonly #named: ((item: Item) => Choice) | undefined;
  #there: { item: Item; name: string; made: HTMLElement }[] = [];

  constructor(into: HTMLElement, make: (item: Item, name: string) => HTMLElement, named?: (item: Item) => Choice) {
    [this.#into, this.#make, this.#named] = [into, make, named];
  }

  add(items: readonly Item[]): void {
    const all = [...this.#there.map(({ item }) => item), ...items];
    const names = this.#named && apart(all.map(this.#named));
    this.#there = all.map((item, nth) => {
      const [name, was] = [names?.[nth]?.[1] ?? "", this.#there[nth]];
      if (was?.name === name) return was;
      const made = this.#make(item, name);
      if (was) was.made.replaceWith(made);
      else this.#into.append(made);
      return { item, name, made };
    });
  }

  /** Has `items` be all there are. */
  set(items: readonly Item[]): void {
    this.#into.replaceChildren();
    this.#there = [];
    this.add(items);
  }
}

/** A compact label for metadata or a state, in sentence case. */
export const pill = (label: string, tone?: "good" | "warn" | "wait" | "bad"): HTMLElement =>
  el("span", { class: "pill", "data-tone": tone }, label.charAt(0).toUpperCase() + label.slice(1));

/** How a run, or what starts one, may stand. */
export type Stated = State | ScheduleState | FeedState;
/** What each way of standing is called, and its tone: one without words here does not compile, so none is shown by its own name. */
const STANDS: Record<Stated, readonly [says: string, tone?: "good" | "warn" | "wait" | "bad"]> = {
  admitted: ["Starting"],
  running: ["Running", "good"],
  parked: ["Waiting for you", "wait"],
  completed: ["Completed"],
  failed: ["Failed", "bad"],
  stopped: ["Stopped"],
  lapsed: ["Not answered", "warn"],
  uncertain: ["Result unknown", "warn"],
  active: ["Active"],
  paused: ["Paused"],
  over: ["Ended"],
};
/** How something stands, in words. */
export const stands = (state: Stated): string => STANDS[state][0];
export const statePill = (state: Stated) => pill(...STANDS[state]);
/** A webhook that a restore or an archive stopped for a while. */
export const suspended = () => pill("Suspended", "warn");

/** Short facts of a row, side by side, each in a `div` as what `row` has under its name. */
export const metadata = (...parts: Child[]) => el("div", { class: "metadata numeric" }, ...parts.map((one) => typeof one === "string" ? el("div", {}, one) : one));

/** What a part says where it holds nothing. */
export const empty = (sentence: string) => el("p", { class: "empty" }, sentence);

/** A part of a page under its own heading. */
export const part = (title: string, ...parts: Child[]): HTMLElement => el("section", { class: "part" }, el("h2", {}, title), ...parts);

/** What an object holds, a line for each member, which is `called` so. */
export function facts(of: object, called = (name: string): string => name.replaceAll("_", " ")): HTMLElement {
  const said = (value: unknown) => (typeof value === "string" ? value : JSON.stringify(value));
  return el("dl", {}, ...Object.entries(of).filter(([, value]) => value !== undefined).flatMap(([name, value]) => [el("dt", {}, called(name)), el("dd", {}, said(value))]));
}

export const when = (at: number | undefined): string => (at === undefined ? "" : new Date(at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" }));

export function bytes(count: number): string {
  const units = ["bytes", "kB", "MB", "GB", "TB"];
  const at = count < 1000 ? 0 : Math.min(units.length - 1, Math.floor(Math.log10(count) / 3));
  if (count === 1) return "1 byte";
  return `${at === 0 ? count : (count / 1000 ** at).toFixed(1)} ${units[at]}`;
}

/** Writes `text` into `field`, and reads what stands there. While nobody changed it that is `text` to the letter, and a text of several lines keeps the ends of its own: a field of several lines ends each its own way, and one of a single line leaves the ends out. */
export function holds(field: HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement, text: string): () => string {
  field.value = text;
  const begun = field.value;
  const isOfLines = begun === fielded(text);
  return () => (field.value === begun ? text : isOfLines ? endedAs(text, field.value) : field.value);
}

/** How many are looked through by eye. Where there are more, some of what one is called finds it. */
const MANY = 12;

/** A choice of one among `choices`, by what they are called: no person types what stands for one. */
export function picker(label: string, choices: Choices, { value: first = "", optional = false, chose = () => {} }: { value?: string; optional?: boolean; chose?: () => unknown } = {}): Omit<Control, "read" | "wants"> & { read(): string | undefined; wants(): string | undefined; empties(): void } {
  let value = first;
  const find = el("input", { type: "search", "aria-label": `Find: ${label}`, placeholder: "Find", autocomplete: "off" });
  const select = el("select", { "aria-label": label });
  // Why there is no list, and the way to have it read again.
  const reason = el("span", { role: "status" });
  const unread = el("span", { class: "unread", hidden: "" }, reason, button("Try again", () => choices.again()));
  const element = el("span", { class: "picker" }, select, unread);
  const show = () => {
    const { state } = choices;
    const isWhole = state === "whole";
    // While it is not whole, only what was chosen stands there, by what it was called.
    const now = isWhole ? choices.now : choices.now.filter(([of]) => of === value);
    const isListed = now.some(([of]) => of === value);
    const asked = now.length > MANY ? asRead(find.value).toLowerCase() : "";
    const found = now.filter(([of, words]) => of === value || words.toLowerCase().includes(asked));
    const nothing = state !== "whole" ? SAYS[state] : now.length === 0 ? choices.none : found.length === 0 ? SAYS.unfound : optional ? SAYS.none : SAYS.choose;
    const began: Choice[] = value !== "" && !isListed ? [[value, state === "whole" ? SAYS.gone : SAYS[state]]] : [];
    unread.hidden = state !== "unread";
    reason.textContent = choices.why;
    select.replaceChildren(...[["", nothing] as Choice, ...began, ...found].map(([of, words]) => el("option", { value: of }, words)));
    select.value = value;
    const isMany = now.length > MANY;
    if (isMany === (find.parentElement === element)) return;
    // A list to look through stands open under what finds in it.
    if (isMany) select.setAttribute("size", "6");
    else select.removeAttribute("size");
    element.replaceChildren(...(isMany ? [find] : []), select, unread);
  };
  find.addEventListener("input", show);
  select.addEventListener("change", () => {
    value = select.value;
    chose();
  });
  /** What stands there by no choice of its person's. */
  let taken = first === "" ? "" : undefined;
  /** Has the only one there is stand there, for as long as it is that and its person chose nothing. */
  const takes = () => {
    if (!choices.takesOnly || choices.state !== "whole" || value !== taken) return;
    const [only, other] = choices.now;
    value = taken = only && !other ? only[0] : "";
  };
  const begins = () => {
    value = first;
    taken = first === "" ? "" : undefined;
  };
  choices.watch((isAnother) => {
    // What was chosen from another list is chosen no more. What the page itself began with stays until its person chooses.
    if (isAnother) begins();
    takes();
    show();
  });
  show();
  const wants = () => choices.wants(value === "" ? [] : [value]);
  return {
    element,
    read: () => (wants() === undefined ? value || undefined : undefined),
    wants: () => (wants() === "gone" ? "The one you chose is no longer in the list. Choose again." : wants()),
    clear() {
      begins();
      find.value = "";
      takes();
      show();
    },
    /** Nothing is chosen any more, not even what it began with. */
    empties() {
      value = "";
      show();
    },
  };
}

/** The first number in the JSON `text` that is another once it was read here and sent: past what a double holds, or one that is written as no integer and is sent as one. */
function lost(text: string): string | undefined {
  for (const [token] of text.matchAll(/"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g)) {
    if (token.startsWith('"')) continue;
    const [number, isWhole] = [Number(token), /^-?\d+$/.test(token)];
    if (isWhole ? !Number.isSafeInteger(number) : !Number.isFinite(number) || /^-?\d+$/.test(String(number))) return token;
  }
  return undefined;
}

/** The JSON object that is written as `typed` in what is called `label`. Fails, and says why, where it is none: what a person wrote is never left out unsaid. */
export function object(typed: string, label: string, like = '{"city": "Oslo"}'): object {
  let said: unknown;
  try {
    said = JSON.parse(typed);
  } catch {
    said = undefined;
  }
  if (typeof said !== "object" || said === null || Array.isArray(said)) throw new Missing(`${label} can’t be read. It must be a JSON object, like ${like}.`);
  const other = lost(typed);
  if (other !== undefined) throw new Missing(`${label} has the number ${other}, which this page can’t send exactly.`);
  return said;
}

/** A choice of several among `choices`: each is chosen as one is, stands under the list by what it is called, and can be taken off again. */
export function pickers(label: string, choices: Choices): Omit<Control, "read" | "wants"> & { read(): string[]; wants(): string | undefined; choose(of: string): void } {
  let chosen: string[] = [];
  const held = el("span", { class: "chosen" });
  const one = picker(label, choices, {
    chose() {
      const of = one.read();
      one.clear();
      if (of !== undefined) choose(of);
    },
  });
  const choose = (of: string) => {
    if (!chosen.includes(of)) chosen.push(of);
    show();
  };
  const show = () => {
    held.hidden = chosen.length === 0;
    held.replaceChildren(...chosen.map((of) => {
      const words = choices.now.find(([value]) => value === of)?.[1] ?? (choices.state === "whole" ? SAYS.gone : SAYS[choices.state]);
      return button(`${words} ×`, () => {
        chosen = chosen.filter((other) => other !== of);
        show();
        focuses(one.element.querySelector("select"));
      }, { "aria-label": `Take ${words} off` });
    }));
  };
  choices.watch((isAnother) => {
    if (isAnother) chosen = [];
    show();
  });
  show();
  return {
    element: el("span", { class: "picker" }, one.element, held),
    /** Chooses `of` for its person, beside what they chose. */
    choose,
    read: () => [...chosen],
    // Fewer than were chosen are never taken for them without a word.
    wants: () => {
      const wants = choices.wants(chosen);
      return wants === "gone" ? `Remove anyone marked ${quoted(SAYS.gone)}, or choose again.` : wants;
    },
    clear() {
      chosen = [];
      one.clear();
      show();
    },
  };
}

/** Has `choices` be everyone else of this CYFR, read as `folded` is opened, and each called what they are called by now for as long as that is on the page. */
export function offersPeople({ people }: Ground, choices: Choices, folded: HTMLDetailsElement): void {
  // Whoever came in since is there too, the first time as any other.
  folded.addEventListener("toggle", () => void (folded.open && choices.again(() => people.others())));
  people.says(folded, () => void ((folded.open || choices.state === "whole") && choices.anew()));
}

function control({ kind = "text", value, options = [], choices, optional, like, most, exact, was, typed: tells, wrote, make }: Field, label: string): Control {
  if (make) return make();
  const first = value === undefined ? "" : String(value);
  if (choices) return picker(label, choices, { value: first, ...(optional ? { optional } : {}) });
  if (kind === "check") {
    const element = el("input", { type: "checkbox" });
    element.checked = value === true;
    return { element, read: () => element.checked, clear: () => void (element.checked = value === true) };
  }
  const element =
    kind === "choice" ? el("select", {}, ...options.map(([of, label]) => el("option", { value: of }, label))) : kind === "source" ? el("textarea", { rows: "16", class: "source", spellcheck: "false" }) : kind === "long" || kind === "json" ? el("textarea", { rows: "4", placeholder: like }) : el("input", { type: kind === "number" ? "number" : "text", maxlength: most === undefined ? undefined : String(most), placeholder: like, autocomplete: "off" });
  if (tells) element.addEventListener("change", () => tells(element.value));
  if (wrote) element.addEventListener("input", wrote);
  const stands = holds(element, kind === "choice" ? first || (options[0]?.[0] ?? "") : first);
  const read = (): Value => {
    // What nobody touched is read as it was given, whatever the control made of it.
    const isLeft = stands() === first;
    if (isLeft && was !== undefined) return was;
    const typed = isLeft || kind === "long" || exact ? stands() : element.value.trim();
    if (typed === "") return undefined;
    if (kind === "number" && !exact) return Number.isFinite(Number(typed)) ? Number(typed) : undefined;
    return kind === "json" ? object(typed, label, like) : typed;
  };
  const clear = () => {
    element.value = kind === "choice" ? element.value : first;
    tells?.(element.value);
  };
  // A browser has no text for digits it cannot read: they are no field that was left empty.
  const wants = () => (kind === "number" && (element as HTMLInputElement).validity?.badInput ? `${label} can’t be read. Write it in digits.` : undefined);
  return { element, read, clear, wants };
}
