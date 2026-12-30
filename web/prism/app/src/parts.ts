// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What every page is made of: a heading, lists that are read a piece at a
// time, forms, and buttons that each do one operation. What an operation
// is called, warns of and asks for are the catalog's words.

import type { Appearance } from "./appearance.ts";
import { type Args, type Operation, words } from "./catalog.ts";
import { type Child, type View, button, el, sure } from "./dom.ts";
import { type Kernel, Refused } from "./kernel.ts";
import type { Posture } from "./layout.ts";
import type { Asks } from "./markdown.ts";
import type { People } from "./people.ts";
import type { Place } from "./places.ts";
import { why } from "./thread.ts";

/** What a page stands on. */
export interface Ground {
  kernel: Kernel;
  people: People;
  /** How this person's Prism looks. */
  appearance: Appearance;
  /** What a link and a copy ask the kernel for. */
  asks: Asks;
  go(place: Place): void;
  /** How the screen is held: a desk's, or one in a hand. */
  posture(): Posture;
}

/** What an operation does that is not undone: it is asked for twice. */
const ENDS = /\.(?:delete|remove|revoke|deny|demote|erase|decline|withdraw|forget|deactivate|empty)$/;

const failure = (error: unknown, otherwise: string): string =>
  error instanceof Refused && error.refusal.class === "confirmation_required"
    ? "Your CYFR asks you to sign for this. It is done once you do."
    : why(error, otherwise);

type Value = unknown;
export interface Field {
  /** The argument it fills in, whose word is the catalog's unless `label` says another. */
  name: string;
  kind?: "text" | "long" | "number" | "check" | "json" | "choice";
  label?: string;
  value?: string | number | boolean;
  options?: Choice[];
  optional?: boolean;
  /** What such a thing looks like. */
  like?: string;
  /** Its text is read to the letter: the spaces at its ends are its own. */
  exact?: boolean;
  /** A control of its own, of several parts, in the place of one of `kind`. */
  make?(): Control;
}
/** What a person fills in, how it is read, and how it is as it was at first again. */
export interface Control {
  element: HTMLElement;
  read(): unknown;
  clear(): void;
}
type Filled = Record<string, any>;

/** One of the things to choose from: the value that is sent for it, and what it is called. */
export type Choice = [value: string, words: string];

/** A list on a page, which can be read again. */
export interface Listing {
  element: HTMLElement;
  again(): Promise<void>;
}

export class Page implements View {
  readonly #returns: (() => unknown)[] = [];
  #lost = false;
  readonly element: HTMLElement;
  readonly ground: Ground;
  readonly #actions = el("div", { class: "page-actions", hidden: "" });
  readonly #body = el("div", { class: "body" });
  readonly #trouble = el("p", { class: "trouble", role: "alert" });
  readonly #feedback = el("p", { class: "feedback", role: "status" });

  constructor(ground: Ground, title: string, sentence = "") {
    this.ground = ground;
    this.element = el("section", { class: "sheet" },
      el("header", { class: "page-head" },
        el("div", { class: "page-title" }, el("h1", {}, title), sentence !== "" && el("p", { class: "quiet" }, sentence)),
        this.#actions,
      ),
      this.#trouble,
      this.#feedback,
      this.#body,
    );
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

  say(sentence: string): void {
    this.#feedback.textContent = "";
    this.#trouble.textContent = sentence;
  }

  /** Acknowledges an action in the page's quiet status area. */
  feedback(sentence: string): void {
    this.#trouble.textContent = "";
    this.#feedback.textContent = sentence;
  }

  /** Does something, and says why where it was not done. Resolves to what came of it, or nothing. */
  async does<Made>(run: () => Promise<Made>, otherwise = "That could not be done.", say = (sentence: string) => this.say(sentence)): Promise<Made | undefined> {
    this.#feedback.textContent = "";
    say("");
    try {
      return await run();
    } catch (error) {
      say(failure(error, otherwise));
      return undefined;
    }
  }

  /** A button that does `op`, and then what follows from it. */
  act<Name extends Operation>(op: Name, args: Args<Name>, then: () => unknown = () => {}, label = words(op).title): HTMLButtonElement {
    const run = async () => {
      made.disabled = true;
      const done = await this.does(() => this.ground.kernel.call(op, args));
      made.disabled = false;
      if (done !== undefined) then();
    };
    const { sentence } = words(op);
    const made = ENDS.test(op) ? sure(label, run, undefined, sentence ? () => this.feedback(sentence) : undefined) : button(label, run);
    return made;
  }

  /** A form for `op`, folded away until it is wanted. `args` makes the call of what was filled in, and `sentence` is said before it is sent. */
  form<Name extends Operation>(op: Name, fields: Field[], args: (filled: Filled) => Args<Name>, then: (answer: any) => unknown = () => {}, title = words(op).title, sentence = words(op).sentence): HTMLElement {
    const { labels } = words(op);
    const made = fields.map((field) => ({ field, ...control(field) }));
    const trouble = el("p", { class: "trouble", role: "alert" });
    const run = async () => {
      send.disabled = true;
      const filled: Filled = {};
      const answer = await this.does(async () => {
        for (const { field, read } of made) {
          const value = read();
          if (value === undefined && !field.optional) throw new Missing(`${field.label ?? labels[field.name] ?? field.name} is missing, or cannot be read.`);
          if (value !== undefined) filled[field.name] = value;
        }
        return this.ground.kernel.call(op, args(filled));
      }, undefined, (sentence) => void (trouble.textContent = sentence));
      send.disabled = false;
      if (answer === undefined) return;
      close();
      for (const { clear } of made) clear();
      then(answer);
    };
    const send = button(title, run, { class: "send" });
    const summary = el("summary", {}, title);
    const close = () => {
      trouble.textContent = "";
      folded.open = false;
      summary.focus();
    };
    const folded = el(
      "details",
      { class: "form" },
      summary,
      el("div", { class: "form-panel" },
        sentence !== undefined && el("p", { class: "quiet" }, sentence),
        // No form element: a sandboxed page submits none.
        ...made.map(({ field, element }) => {
          const label = field.label ?? labels[field.name] ?? field.name;
          return field.make ? el("fieldset", {}, el("legend", {}, label), element) : el("label", {}, el("span", {}, label), element);
        }),
        trouble,
        el("div", { class: "form-actions" }, button("Cancel", close), send),
      ),
    );
    folded.addEventListener("keydown", (event) => {
      if (event.key !== "Escape" || !folded.open) return;
      event.stopPropagation();
      close();
    });
    return folded;
  }

  /** Has `run` done each time the home is back that was out of reach, or that began again: what the page shows may be of before. */
  returns(run: () => unknown): void {
    this.#returns.push(run);
  }
  reach(live: boolean, restarted: boolean): void {
    if (live && (this.#lost || restarted)) for (const run of this.#returns) run();
    this.#lost = !live;
  }

  /**
   * A list whose rows may ask for it to be read again. `load` reads a piece at a time, each from the `next` of the one before; one that is `anew` is of another list than the pieces before it, and stands in their place.
   * What it `says` stands below the items, or for them where there are none, for as long as a look later may find it otherwise. Retry then does what it `asks` first. Where reading failed it reads that piece again, and does nothing else.
   */
  list<Item>(load: (next?: string) => Promise<{ items: Item[]; next?: string | undefined; anew?: boolean; says?: string | undefined; asks?: (() => Promise<unknown>) | undefined }>, row: (item: Item, again: () => unknown) => HTMLElement, none: string): Listing {
    const empty = (sentence: string, state = "empty") => el("p", { class: state, role: "status" }, sentence);
    const rows = el("div", { class: "rows" }, empty("Loading…", "loading"));
    const more = button("More", () => read(from), { class: "more" });
    const retry = button("Retry", () => read(failed, asks), { class: "retry", hidden: "" });
    more.hidden = true;
    let from: string | undefined;
    /** What was read as it failed, or nothing for the whole. */
    let failed: string | undefined;
    let asks: (() => Promise<unknown>) | undefined;
    /** Which reading is the last one that was asked for: an older one's answer is dropped. */
    let reading = 0;
    const read = async (next?: string, before?: () => Promise<unknown>) => {
      const mine = ++reading;
      let asked = !before;
      message.textContent = before ? "Asking again…" : "";
      more.disabled = retry.disabled = true;
      rows.setAttribute("aria-busy", "true");
      try {
        await before?.();
        asked = true;
        if (mine !== reading) return;
        const page = await load(next);
        if (mine !== reading) return;
        if (next === undefined || page.anew) rows.replaceChildren();
        rows.append(...page.items.map((item) => row(item, () => read())));
        if (rows.children.length === 0 && page.says === undefined) rows.append(empty(none));
        from = page.next;
        failed = undefined;
        asks = page.asks;
        message.textContent = page.says ?? "";
        retry.hidden = page.says === undefined;
        more.hidden = from === undefined;
      } catch (error) {
        if (mine !== reading) return;
        failed = next;
        if (asked) asks = undefined;
        retry.hidden = false;
        message.textContent = failure(error, "This list could not be read.");
        more.hidden = true;
        if (next === undefined) rows.replaceChildren();
      } finally {
        if (mine === reading) {
          rows.setAttribute("aria-busy", "false");
          more.disabled = retry.disabled = false;
        }
      }
    };
    const message = el("span", { role: "status" });
    const actions = el("div", { class: "list-actions" }, el("div", { class: "list-error" }, message, retry), more);
    void read();
    return { element: el("div", { class: "listing" }, rows, actions), again: () => read() };
  }
}

/** What was not filled in, said as a refusal would be. */
export class Missing extends Refused {
  constructor(message: string) {
    super({ class: "invalid_argument", reason: "missing", message, stage: "surface" });
  }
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
  button(
    label,
    async () => {
      const filled = await page.does(() => kernel.form(act));
      if (filled?.state === "signing") page.say("Your CYFR asks you to sign for this. It is done once you do.");
      if (filled?.state === "done") await then.again();
    },
    { class: "primary" },
  );


/** One thing in a list: what it is, how it stands, and what can be done with it. */
export function row(what: Child, stands: Child, ...acts: Child[]): HTMLElement {
  return el("div", { class: "row" },
    el("div", { class: "what" }, el("strong", {}, what), !!stands && el("span", { class: "quiet row-meta" }, stands)),
    acts.some((act) => act !== undefined && act !== false) && el("div", { class: "acts" }, ...acts),
  );
}

/** A compact label for metadata or a state, in sentence case. */
export const pill = (label: string, tone?: "good" | "warn" | "bad"): HTMLElement =>
  el("span", { class: "pill", "data-tone": tone }, label.charAt(0).toUpperCase() + label.slice(1));

/** How a run, or what starts one, stands. */
export const statePill = (state: string) => pill(
  state,
  state === "failed" ? "bad" : ["parked", "lapsed", "uncertain"].includes(state) ? "warn" : state === "running" ? "good" : undefined,
);

/** Short facts of a row, side by side. */
export const metadata = (...parts: Child[]) => el("span", { class: "metadata numeric" }, ...parts.map((one) => typeof one === "string" ? el("span", {}, one) : one));

/** What a part says where it holds nothing. */
export const empty = (sentence: string) => el("p", { class: "empty" }, sentence);

/** A part of a page under its own heading. */
export const part = (title: string, ...parts: Child[]): HTMLElement => el("section", { class: "part" }, el("h2", {}, title), ...parts);

/** What an object holds, a line for each member. */
export function facts(of: object): HTMLElement {
  const said = (value: unknown) => (typeof value === "string" ? value : JSON.stringify(value));
  return el("dl", {}, ...Object.entries(of).filter(([, value]) => value !== undefined).flatMap(([name, value]) => [el("dt", {}, name.replaceAll("_", " ")), el("dd", {}, said(value))]));
}

export const when = (at: number | undefined): string => (at === undefined ? "" : new Date(at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" }));

export function bytes(count: number): string {
  const units = ["bytes", "kB", "MB", "GB", "TB"];
  const at = count < 1000 ? 0 : Math.min(units.length - 1, Math.floor(Math.log10(count) / 3));
  if (count === 1) return "1 byte";
  return `${at === 0 ? count : (count / 1000 ** at).toFixed(1)} ${units[at]}`;
}

/** The parts of a list a person typed: by commas, spaces or lines. */
export const several = (typed: string): string[] => typed.split(/[\s,]+/).filter(Boolean);

/** Writes `text` into `field`, and reads what stands there. While nobody changed it that is `text` to the letter: a field of several lines ends each its own way, and one of a single line leaves the ends out. */
export function holds(field: HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement, text: string): () => string {
  field.value = text;
  const begun = field.value;
  return () => (field.value === begun ? text : field.value);
}

function control({ kind = "text", value, options = [], like, exact, make }: Field): Control {
  if (make) return make();
  const first = value === undefined ? "" : String(value);
  if (kind === "check") {
    const element = el("input", { type: "checkbox" });
    element.checked = value === true;
    return { element, read: () => element.checked, clear: () => void (element.checked = value === true) };
  }
  const element =
    kind === "choice" ? el("select", {}, ...options.map(([of, label]) => el("option", { value: of }, label))) : kind === "long" || kind === "json" ? el("textarea", { rows: "4", placeholder: like }) : el("input", { type: kind === "number" ? "number" : "text", placeholder: like, autocomplete: "off" });
  const stands = holds(element, kind === "choice" ? first || (options[0]?.[0] ?? "") : first);
  const read = (): Value => {
    const typed = kind === "long" || exact ? stands() : element.value.trim();
    if (typed === "") return undefined;
    if (kind === "number") return Number.isFinite(Number(typed)) ? Number(typed) : undefined;
    if (kind !== "json") return typed;
    try {
      const said: unknown = JSON.parse(typed);
      return typeof said === "object" && said !== null && !Array.isArray(said) ? said : undefined;
    } catch {
      return undefined;
    }
  };
  return { element, read, clear: () => void (element.value = kind === "choice" ? element.value : first) };
}
